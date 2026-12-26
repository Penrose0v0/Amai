/** 模拟的 Hub 与 Node：页面的测试都建立在它上面，所以它自己的行为要与真的一致。全部经契约调用，不看内部的表。 */
import type { MessageInitShape } from '@bufbuild/protobuf'
import { timestampFromDate, timestampMs, type Timestamp } from '@bufbuild/protobuf/wkt'
import { afterEach, beforeEach, describe, expect, test, vi } from 'vitest'
import { NodeService } from '@/gen/amai/node/v1/node_pb'
import { ActivityService } from '@/gen/amai/v1/activity_pb'
import { PrivacyLevel } from '@/gen/amai/v1/common_pb'
import { EvidenceService } from '@/gen/amai/v1/evidence_pb'
import { MemoryService } from '@/gen/amai/v1/memory_pb'
import { type ObservationHit, ObservationService, type SearchObservationsRequestSchema } from '@/gen/amai/v1/observation_pb'
import { PeopleService } from '@/gen/amai/v1/people_pb'
import { EvidenceRole, EvidenceState, MatchMode } from '@/gen/amai/v1/records_pb'
import { StatusService } from '@/gen/amai/v1/status_pb'
import { setBackend } from '@/lib/backend'
import { isHubUnreachable } from '@/lib/errors'
import { dayString, startOfDay } from '@/lib/format'
import { call, stream } from '@/lib/rpc'
import { createMockBackend } from './backend'

function connect(params: Record<string, string> = {}) {
  const backend = createMockBackend(new URLSearchParams({ lang: 'zh-Hans', ...params }))
  setBackend(backend)
  return backend.world
}

const at = (time: Date | number) => timestampFromDate(new Date(time))
const ms = (time: Timestamp | undefined) => timestampMs(time!)

async function search(request: MessageInitShape<typeof SearchObservationsRequestSchema> = {}) {
  const hits: ObservationHit[] = []
  let pageToken = ''
  do {
    const page = await call(ObservationService.method.searchObservations, { pageSize: 30, ...request, pageToken })
    hits.push(...page.hits)
    pageToken = page.nextPageToken
  } while (pageToken !== '')
  return hits
}

let world: ReturnType<typeof connect>
beforeEach(() => {
  world = connect()
})

describe('content', () => {
  test.each(['zh-Hans', 'en', 'ja'])('has activities, memories, people and observations in %s', async (lang) => {
    connect({ lang })
    const today = await call(ActivityService.method.listDayActivities, { day: dayString(new Date()) })
    expect(today.activities.length).toBeGreaterThan(5)
    expect((await call(PeopleService.method.listPeopleOverview, {})).people.length).toBeGreaterThan(3)
    expect((await call(MemoryService.method.searchMemories, { categories: ['work'] })).memories.length).toBeGreaterThan(5)
    const hits = await search()
    expect(hits.length).toBeGreaterThan(40)
    expect(hits.every((hit) => hit.excerpt !== '' || hit.scope === 'app' || hit.id === 'preview-no-image-3' || hit.visibleBytes === 0)).toBe(true)
    if (lang === 'en') expect(today.activities.filter((activity) => /[\u3040-\u30ff\u4e00-\u9fff]/.test(activity.title))).toEqual([])
  })

  test('can be empty or large', async () => {
    connect({ scale: 'empty' })
    expect(await search()).toEqual([])
    expect((await call(ObservationService.method.getLatestObservationTime, {})).latestTime).toBeUndefined()
    connect({ scale: 'large' })
    const hits = await search()
    expect(hits.length).toBeGreaterThan(1000)
    expect(new Set(hits.map((hit) => hit.id)).size).toBe(hits.length)
  })

  test.each(['2026-12-04T00:04:00+09:00', '2026-12-04T03:00:00+09:00', '2026-12-04T23:50:00+09:00'])('is never in the future (%s)', async (now) => {
    vi.setSystemTime(new Date(now))
    connect()
    const hits = await search()
    expect(Math.max(...hits.map((hit) => ms(hit.lastSeen)))).toBeLessThanOrEqual(Date.now())
    expect((await search({ fromTime: at(startOfDay(new Date())) })).length).toBeGreaterThan(3)
  })
})

describe('searching the screen history', () => {
  test('merges a screen that stayed the same and counts how often it was seen', async () => {
    const merged = (await search()).filter((hit) => hit.id.startsWith('preview-repeat'))
    expect(merged).toHaveLength(1)
    expect(merged[0]).toMatchObject({ id: 'preview-repeat-4', count: 4 })
    expect(ms(merged[0]?.lastSeen) - ms(merged[0]?.firstSeen)).toBe(180_000)
  })

  test('is newest first, limited to the range and the application', async () => {
    const start = startOfDay(new Date())
    const today = await search({ fromTime: at(start), toTime: at(new Date()) })
    expect(today.map((hit) => ms(hit.lastSeen))).toEqual([...today.map((hit) => ms(hit.lastSeen))].sort((a, b) => b - a))
    expect(today.every((hit) => ms(hit.firstSeen) >= start.getTime())).toBe(true)
    const figma = await search({ bundleIds: ['com.figma.Desktop'] })
    expect(figma.length).toBeGreaterThan(0)
    expect(new Set(figma.map((hit) => hit.appName))).toEqual(new Set(['Figma']))
  })

  test('finds all words or any of them, in titles and text', async () => {
    connect({ lang: 'en' })
    const all = await search({ keywords: 'orbit sync', match: MatchMode.ALL })
    const any = await search({ keywords: 'orbit sync', match: MatchMode.ANY })
    expect(all.length).toBeGreaterThan(0)
    expect(any.length).toBeGreaterThan(all.length)
    expect(await search({ keywords: 'no such words anywhere' })).toEqual([])
  })
})

describe('privacy levels', () => {
  test('of a block are shared by every observation that shows it, and reach what was derived from it', async () => {
    const { observation } = await call(ObservationService.method.getObservation, { id: 'preview-repeat-1' })
    const block = observation!.blocks[0]!
    await call(ObservationService.method.setBlockPrivacy, { blockIds: [block.id], level: PrivacyLevel.L3 })
    const other = (await call(ObservationService.method.getObservation, { id: 'preview-repeat-4' })).observation!
    expect(other.blocks.find(({ id }) => id === block.id)).toMatchObject({ privacyLevel: PrivacyLevel.L3, privacyBasis: 'user' })
    expect(other.disclosure?.maxLevel).toBe(PrivacyLevel.L3)

    const { activities } = await call(ActivityService.method.listDayActivities, { day: dayString(new Date()) })
    const derived = []
    for (const activity of activities) {
      const { links } = await call(EvidenceService.method.listEvidence, { source: { ref: { case: 'activityId', value: activity.id } } })
      if (links.some((link) => link.target?.target.value === 'preview-repeat-1')) derived.push(activity)
    }
    expect(derived.length).toBeGreaterThan(0)
    for (const activity of derived) expect(activity.privacyLevel).toBeGreaterThanOrEqual(PrivacyLevel.L3)
  })
})

test('frames of an activity come from its own windows while something else is going on', async () => {
  const { activities } = await call(ActivityService.method.listDayActivities, { day: dayString(new Date()) })
  const framesOf = async (title: string) => {
    const { id, startTime, endTime } = activities.find((activity) => activity.title === title)!
    const range = { ...(startTime ? { fromTime: startTime } : {}), ...(endTime ? { toTime: endTime } : {}) }
    const [own, all] = await Promise.all([{ ...range, activityId: id }, range].map((request) => call(ObservationService.method.listFrames, request)))
    return { own: own!.frames.map((frame) => frame.appName), all: all!.frames.map((frame) => frame.appName) }
  }
  expect(await framesOf('看本地优先软件的讲座录像')).toEqual({ own: ['Safari'], all: ['Safari', 'Terminal', 'Terminal'] })
  expect((await framesOf('用第 3 批数据跑 Orbit 批量标注')).own).toEqual(['Code', 'Terminal', 'Terminal'])
})

describe('erasing a time range', () => {
  const moment = async (id: string) => (await call(ObservationService.method.getObservation, { id })).observation!.wallTime

  test('previews exactly what is then deleted, and changes nothing before', async () => {
    const before = await search()
    const range = { fromTime: at(startOfDay(new Date())), toTime: at(new Date()) }
    const preview = await call(ObservationService.method.previewErase, range)
    expect(preview.counts!.observations).toBeGreaterThan(10)
    expect(preview.deletedActivities.length).toBeGreaterThan(0)
    expect(await search()).toEqual(before)

    const erased = await call(ObservationService.method.eraseRange, range)
    expect(erased.counts).toEqual(preview.counts)
    expect(erased.deletedActivities).toBe(preview.deletedActivities.length)
    expect(erased.deletedMemories).toBe(preview.deletedMemories.length)
    expect(await search(range)).toEqual([])
    for (const { id } of preview.deletedActivities) await expect(call(ActivityService.method.getActivity, { id })).rejects.toThrow()
  })

  test('of one moment leaves activities that still have other sources, marked as such', async () => {
    const time = await moment('preview-repeat-1')
    const preview = await call(ObservationService.method.previewErase, { fromTime: time, toTime: time })
    expect(preview.counts?.observations).toBe(1)
    expect(preview.deletedActivities).toEqual([])
    expect(preview.retainedActivities.length).toBeGreaterThan(0)

    await call(ObservationService.method.eraseRange, { fromTime: time, toTime: time })
    const activityId = preview.retainedActivities[0]!.id
    const { links } = await call(EvidenceService.method.listEvidence, { source: { ref: { case: 'activityId', value: activityId } } })
    const lost = links.filter((link) => link.state === EvidenceState.SOURCE_DELETED)
    expect(lost.map((link) => link.target?.target.value)).toContain('preview-repeat-1')
    expect(links.some((link) => link.role === EvidenceRole.KEY && link.state === EvidenceState.VALID)).toBe(true)
  })

  test('refuses a range that ends before it starts', async () => {
    await expect(call(ObservationService.method.previewErase, { fromTime: at(Date.now()), toTime: at(Date.now() - 1000) })).rejects.toMatchObject({ rawMessage: 'the time range is not valid' })
  })
})

test('merging two people can be undone', async () => {
  const overview = async () => (await call(PeopleService.method.listPeopleOverview, {})).people
  const before = await overview()
  const [kept, merged] = before
  const { merge } = await call(PeopleService.method.mergePeople, { keepingId: kept!.person!.id, mergingId: merged!.person!.id })
  const during = await overview()
  expect(during).toHaveLength(before.length - 1)
  expect(during.find(({ person }) => person?.id === kept!.person!.id)?.memoryCount).toBeGreaterThanOrEqual(kept!.memoryCount)
  await call(PeopleService.method.undoPersonMerge, { mergeId: merge!.id })
  expect((await overview()).map(({ person, memoryCount }) => [person?.id, memoryCount]).sort()).toEqual(before.map(({ person, memoryCount }) => [person?.id, memoryCount]).sort())
})

describe('the connection', () => {
  afterEach(() => vi.useRealTimers())

  test('starts the change stream with a reset and reports each write', async () => {
    const changes = stream(StatusService.method.watchChanges, {})
    expect((await changes.next()).value).toMatchObject({ resetRequired: true, changes: [] })
    const next = changes.next()
    await call(ObservationService.method.setObservationPrivacy, { observationId: 'preview-ax', level: PrivacyLevel.L1 })
    const batch = (await next).value!
    expect(batch.resetRequired).toBe(false)
    expect(batch.changes.length).toBeGreaterThan(0)
    await changes.return()
  })

  test('cuts off the Hub but not the Node', async () => {
    world.setReachable(false)
    expect(isHubUnreachable(await call(ObservationService.method.getObservation, { id: 'preview-ax' }).catch((error: unknown) => error))).toBe(true)
    expect((await call(NodeService.method.getPreferences, {})).preferences?.locale).toBe('zh-Hans')
    world.setReachable(true)
    expect((await call(ObservationService.method.getObservation, { id: 'preview-ax' })).observation?.id).toBe('preview-ax')
  })
})
