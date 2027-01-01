/** 感知数据、来源、活动、记忆与笔记。 */
import { Code, ConnectError, type ServiceImpl } from '@connectrpc/connect'
import { type ActivityService, ActivityWriteResult } from '@/gen/amai/v1/activity_pb'
import { PrivacyLevel } from '@/gen/amai/v1/common_pb'
import type { EvidenceService } from '@/gen/amai/v1/evidence_pb'
import { MemoryOrder, type MemoryService } from '@/gen/amai/v1/memory_pb'
import { type NoteScope, type NoteService } from '@/gen/amai/v1/note_pb'
import { ContextField, type ObservationService } from '@/gen/amai/v1/observation_pb'
import { EvidenceRole, MemoryStatus } from '@/gen/amai/v1/records_pb'
import { ChangeKind } from '@/gen/amai/v1/status_pb'
import { saveActivity } from '../domain/activities'
import { activeMemory, confirmMemory, createMemory, deleteMemoryRows, resolveMemory, retireMemory, updateMemory } from '../domain/memories'
import {
  deleteActivityRow,
  erase,
  evenlySampled,
  searchObservations,
  setBlockLevel,
  setContextLevel,
  setObservationLevel,
  type Erasure,
} from '../domain/observations'
import { activityRecord, disclosure, evidenceLink, evidenceTarget, memoryRecord, millis, observationBlock, stamp, targetOf } from '../records'
import { dayString } from '../seed/clock'
import { folded, keywordsOf, matches, paged, targetKey, type ContextRow, type MemoryRow, type NoteRow, type ObservationRow, type SourceLoss, type Store } from '../store'
import type { MockWorld } from '../world'

const MEMORY_CATEGORIES = ['general', 'work', 'goals', 'social', 'health', 'finance']

function observationOf(store: Store, id: string): ObservationRow {
  const row = store.observations.get(id)
  if (!row) throw new ConnectError('observation not found', Code.NotFound)
  return row
}

/** 一条活动的证据所在的窗口：引用的屏幕记录，以及引用的文字在这段时间里出现过的地方。 */
function evidenceWindows(store: Store, activityId: string, rows: readonly ObservationRow[]): Set<ContextRow> {
  const targets = (store.links.get(targetKey({ kind: 'activity', id: activityId })) ?? []).map(({ target }) => target)
  const observations = targets.flatMap((target) => (target.kind === 'observation' ? (store.observations.get(target.id) ?? []) : []))
  const blocks = new Set(targets.flatMap((target) => (target.kind === 'block' ? target.id : [])))
  const showing = rows.filter((row) => [...row.blocks, ...row.axBlocks].some((block) => blocks.has(block.id)))
  return new Set([...observations, ...showing].map((row) => row.context))
}

const optional = <K extends string, V>(key: K, value: V | undefined) => (value === undefined ? {} : { [key]: value }) as { [P in K]?: V }

const counts = ({ captures, observations, blocks }: Erasure) => ({ captures, observations, blocks })

export function observationService({ store }: MockWorld): ServiceImpl<typeof ObservationService> {
  /** 删除是否生效与是否合法都由时间段决定：开始不能晚于结束。 */
  const range = ({ fromTime, toTime }: { fromTime?: Parameters<typeof millis>[0]; toTime?: Parameters<typeof millis>[0] }): [number, number] => {
    if (!fromTime || !toTime || millis(toTime) < millis(fromTime)) throw new ConnectError('the time range is not valid', Code.InvalidArgument)
    return [millis(fromTime), Math.min(millis(toTime), Date.now())]
  }
  return {
    searchObservations(request) {
      const hits = searchObservations(store, {
        from: request.fromTime ? millis(request.fromTime) : -Infinity,
        to: request.toTime ? millis(request.toTime) : Infinity,
        bundleIds: request.bundleIds,
        appName: request.appName,
        windowTitle: request.windowTitle,
        keywords: keywordsOf(request.keywords),
        match: request.match,
      })
      const { page, nextPageToken } = paged(hits, request.pageSize, request.pageToken)
      return {
        hits: page.map(({ latest, firstSeen, lastSeen, count, excerpt }) => ({
          id: latest.id,
          firstSeen: stamp(firstSeen),
          lastSeen: stamp(lastSeen),
          count,
          scope: latest.scope,
          appName: latest.context.app.name,
          bundleId: latest.context.app.bundle,
          ...optional('windowTitle', latest.context.title),
          excerpt,
          visibleBytes: latest.blocks.reduce((total, block) => total + new TextEncoder().encode(block.text).length, 0),
          partial: false,
          disclosure: disclosure(store, latest),
        })),
        nextPageToken,
      }
    },
    getObservation({ id }) {
      const row = observationOf(store, id)
      const { app, title } = row.context
      const window = row.scope === 'window'
      return {
        observation: {
          id: row.id,
          captureId: `capture-${row.id}`,
          deviceId: 'mock-device',
          wallTime: stamp(row.time),
          triggerKind: row.trigger,
          idleSeconds: row.idleSeconds,
          keyIdleSeconds: row.keyIdleSeconds,
          ...(row.axFocus ? { axFocus: { role: row.axFocus.role ?? '', blockId: row.axFocus.id, empty: false, editable: true } } : {}),
          scope: row.scope,
          appName: app.name,
          bundleId: app.bundle,
          ...optional('windowTitle', title),
          appPrivacyLevel: row.context.appLevel,
          titlePrivacyLevel: title === undefined ? PrivacyLevel.UNSPECIFIED : row.context.titleLevel,
          focused: true,
          ocrState: !window ? 'skipped:app' : row.blocks.length === 0 ? 'empty' : 'fresh',
          blocks: row.blocks.map(observationBlock),
          axState: row.axBlocks.length > 0 ? 'fresh' : 'none',
          axBlocks: row.axBlocks.map(observationBlock),
          axTruncated: false,
          ...(window ? { frame: { x: 0, y: 0, width: 1440, height: 900 }, zOrder: 0, layer: 0, visibleFraction: 1 } : {}),
          partial: false,
          redactionCount: row.redactionCount,
          truncated: row.truncated,
          redactionVersion: 1,
          disclosure: disclosure(store, row),
        },
      }
    },
    listFrames(request) {
      const activity = request.activityId === '' ? undefined : store.activities.get(request.activityId)
      const from = request.fromTime ? millis(request.fromTime) : (activity?.start ?? -Infinity)
      const to = request.toTime ? millis(request.toTime) : (activity?.end ?? Infinity)
      const inRange = [...store.observations.values()].filter((row) => row.time >= from && row.time <= to).sort((a, b) => a.time - b.time)
      const rows = inRange.filter((row) => row.image === 'stored')
      // 同时进行的几件事各有各的窗口：给了活动时先取它的证据所在的窗口，那里没有画面才取别的。
      const windows = activity ? evidenceWindows(store, activity.id, inRange) : new Set()
      const own = rows.filter((row) => windows.has(row.context))
      return {
        frames: evenlySampled(own.length > 0 ? own : rows, request.limit || 24).map((row) => ({
          id: row.id,
          time: stamp(row.time),
          appName: row.context.app.name,
          ...optional('windowTitle', row.context.title),
          focused: true,
        })),
      }
    },
    getLatestObservationTime(request) {
      const from = request.fromTime ? millis(request.fromTime) : -Infinity
      const to = request.toTime ? millis(request.toTime) : Infinity
      const latest = Math.max(...[...store.observations.values()].map((row) => row.time).filter((time) => time >= from && time <= to))
      return Number.isFinite(latest) ? { latestTime: stamp(latest) } : {}
    },
    setBlockPrivacy({ blockIds, level }) {
      const blocks = blockIds.map((id) => store.blocks.get(id)).filter((block) => block !== undefined)
      setBlockLevel(store, blocks, level)
      return { updated: blocks.length }
    },
    setContextPrivacy({ observationId, field, level }) {
      const { context } = observationOf(store, observationId)
      setContextLevel(store, context, field === ContextField.APP ? 'app' : 'title', level)
      return { changed: true }
    },
    setObservationPrivacy({ observationId, level }) {
      setObservationLevel(store, observationOf(store, observationId), level)
      return {}
    },
    previewErase(request) {
      // 在一份拷贝上真的删一遍，原样不动。
      const erasure = erase(store.clone(), ...range(request))
      return {
        counts: counts(erasure),
        deletedActivities: erasure.deletedActivities,
        deletedMemories: erasure.deletedMemories,
        retainedActivities: erasure.retainedActivities,
        retainedMemories: erasure.retainedMemories,
        deletedPeople: erasure.deletedPeople,
      }
    },
    eraseRange(request) {
      const erasure = erase(store, ...range(request))
      store.changed([ChangeKind.TOMBSTONE, 'erase'], [ChangeKind.ACTIVITY, ''], [ChangeKind.MEMORY, ''], [ChangeKind.PERSON, ''])
      return {
        counts: counts(erasure),
        deletedActivities: erasure.deletedActivities.length,
        deletedMemories: erasure.deletedMemories.length,
        retainedActivities: erasure.retainedActivities.length,
        retainedMemories: erasure.retainedMemories.length,
        deletedPeople: erasure.deletedPeople.length,
        tombstoneSeq: BigInt(store.nextSerial()),
      }
    },
  }
}

export function evidenceService({ store }: MockWorld): ServiceImpl<typeof EvidenceService> {
  return {
    listEvidence({ source }) {
      const ref = source?.ref
      if (!ref?.case) throw new ConnectError('the source is missing', Code.InvalidArgument)
      const kind = ref.case === 'activityId' ? 'activity' : 'memory'
      const links = store.links.get(targetKey({ kind, id: ref.value })) ?? []
      // 关键证据在前。
      return { links: links.toSorted((a, b) => Number(b.role === EvidenceRole.KEY) - Number(a.role === EvidenceRole.KEY)).map(evidenceLink) }
    },
    describeEvidence({ targets }) {
      return {
        items: targets.map((requested) => {
          const target = targetOf(requested)
          const base = target ? { target: evidenceTarget(target) } : {}
          if (target?.kind === 'activity') {
            const row = store.activities.get(target.id)
            return row ? { ...base, description: { description: { case: 'activity' as const, value: activityRecord(store, row) } } } : base
          }
          if (target?.kind === 'observation') {
            const row = store.observations.get(target.id)
            if (!row) return base
            const value = {
              id: row.id,
              wallTime: stamp(row.time),
              appName: row.context.app.name,
              ...optional('windowTitle', row.context.title),
              excerpt: row.blocks
                .slice(0, 3)
                .map((block) => block.text)
                .join(' · '),
            }
            return { ...base, description: { description: { case: 'observation' as const, value } } }
          }
          const block = target && store.blocks.get(target.id)
          if (!block) return base
          const row = store.firstObservationOf(block)
          const value = {
            blockId: block.id,
            text: block.text,
            privacyLevel: block.level,
            ...(row ? { observationId: row.id, wallTime: stamp(row.time), appName: row.context.app.name, ...optional('windowTitle', row.context.title) } : {}),
          }
          return { ...base, description: { description: { case: 'block' as const, value } } }
        }),
      }
    },
  }
}

export function activityService({ store }: MockWorld): ServiceImpl<typeof ActivityService> {
  const find = (id: string) => {
    const row = store.activities.get(id)
    if (!row) throw new ConnectError('activity not found', Code.NotFound)
    return row
  }
  const newestFirst = () => [...store.activities.values()].sort((a, b) => b.start - a.start || b.serial - a.serial)
  return {
    listDayActivities: ({ day }) => ({
      activities: newestFirst()
        .filter((row) => row.day === day)
        .map((row) => activityRecord(store, row)),
    }),
    getActivity: ({ id }) => ({ activity: activityRecord(store, find(id)) }),
    searchActivities(request) {
      const keywords = keywordsOf(request.keywords)
      const rows = newestFirst().filter(
        (row) =>
          (!request.fromTime || row.end >= millis(request.fromTime)) &&
          (!request.toTime || row.start <= millis(request.toTime)) &&
          (request.categories.length === 0 || request.categories.includes(row.category)) &&
          matches([row.title, row.summary], keywords, request.match),
      )
      const { page, nextPageToken } = paged(rows, request.pageSize, request.pageToken)
      return { activities: page.map((row) => activityRecord(store, row)), nextPageToken }
    },
    saveActivity({ activity }) {
      if (!activity?.startTime || !activity.endTime) throw new ConnectError('the activity has no time range', Code.InvalidArgument)
      const start = millis(activity.startTime)
      const row = saveActivity(
        store,
        {
          id: activity.id === '' ? undefined : activity.id,
          day: activity.day === '' ? dayString(start) : activity.day,
          start,
          end: millis(activity.endTime),
          title: activity.title,
          summary: activity.summary,
          category: activity.category,
          apps: activity.apps,
          confidence: activity.confidence,
          privacy: { level: activity.privacyLevel || PrivacyLevel.L1, basis: 'user', floor: PrivacyLevel.UNSPECIFIED },
        },
        'user',
        Date.now(),
      )
      store.changed([ChangeKind.ACTIVITY, row.id])
      return { result: activity.id === '' ? ActivityWriteResult.CREATED : ActivityWriteResult.UPDATED, id: row.id }
    },
    deleteActivity({ id }) {
      if (!store.activities.has(id)) return { deleted: false }
      deleteActivityRow(store, id, { derived: new Map(), people: new Set() })
      store.changed([ChangeKind.ACTIVITY, id, true], [ChangeKind.EVIDENCE, id])
      return { deleted: true }
    },
    setActivityPrivacy({ id, level }) {
      find(id).privacy = { level, basis: 'user', floor: PrivacyLevel.UNSPECIFIED }
      store.changed([ChangeKind.ACTIVITY, id])
      return {}
    },
    setActivityTopics({ id, categories, automatic }) {
      find(id).topics = automatic ? undefined : { categories, byUser: true }
      store.changed([ChangeKind.ACTIVITY, id])
      return {}
    },
  }
}

export function memoryService({ store }: MockWorld): ServiceImpl<typeof MemoryService> {
  const category = (name: string) => {
    if (!MEMORY_CATEGORIES.includes(name)) throw new ConnectError('unknown memory category', Code.InvalidArgument)
    return name
  }
  return {
    searchMemories(request) {
      const statuses = request.statuses.length > 0 ? request.statuses : [MemoryStatus.ACTIVE]
      const keywords = keywordsOf(request.keywords)
      const rows = [...store.memories.values()].filter(
        (row) =>
          statuses.includes(row.status) &&
          (request.categories.length === 0 || request.categories.includes(row.category)) &&
          (request.section === undefined || (row.section ?? '') === request.section) &&
          matches([row.text, row.section], keywords, request.match),
      )
      if (keywords.length > 0) {
        // 真的 Hub 按全文检索的相关度排；这里数命中的次数，够看出"不是按分类排的"。
        const hits = (row: MemoryRow) => keywords.reduce((total, word) => total + folded(row.text).split(word).length - 1, 0)
        rows.sort((a, b) => hits(b) - hits(a) || a.serial - b.serial)
      } else if (request.order === MemoryOrder.RECENTLY_UPDATED) {
        rows.sort((a, b) => b.updatedAt - a.updatedAt || b.serial - a.serial)
      } else {
        const bytes = (a = '', b = '') => (a < b ? -1 : a > b ? 1 : 0)
        rows.sort((a, b) => bytes(a.category, b.category) || bytes(a.section, b.section) || a.position - b.position || a.serial - b.serial)
      }
      const { page, nextPageToken } = paged(rows, request.pageSize, request.pageToken)
      return { memories: page.map((row) => memoryRecord(store, row)), nextPageToken }
    },
    getMemory({ id }) {
      const row = resolveMemory(store, id)
      if (!row) throw new ConnectError('memory not found', Code.NotFound)
      return { memory: memoryRecord(store, row) }
    },
    createMemory(request) {
      if (request.privacyLevel === PrivacyLevel.UNSPECIFIED) throw new ConnectError('privacy_level must be a privacy level (L0–L4)', Code.InvalidArgument)
      const { row, existed } = createMemory(
        store,
        {
          category: category(request.category),
          section: request.section,
          text: request.text,
          attributes: request.attributes,
          sourceDays: request.sourceDays,
          privacy: { level: request.privacyLevel, basis: 'user', floor: PrivacyLevel.UNSPECIFIED },
        },
        'user',
        Date.now(),
      )
      store.changed([ChangeKind.MEMORY, row.id])
      return { id: row.id, alreadyExisted: existed }
    },
    updateMemory(request) {
      const changed = updateMemory(
        store,
        request.id,
        {
          ...(request.text === undefined ? {} : { text: request.text }),
          ...(request.moveSection ? { section: request.section } : {}),
          ...(request.attributes ? { attributes: request.attributes.values } : {}),
        },
        'user',
        Date.now(),
      )
      store.changed([ChangeKind.MEMORY, request.id])
      return { changed }
    },
    confirmMemory({ id }) {
      confirmMemory(store, id, Date.now())
      store.changed([ChangeKind.MEMORY, id])
      return {}
    },
    retireMemory({ id }) {
      const retired = retireMemory(store, id, 'user', Date.now())
      store.changed([ChangeKind.MEMORY, id])
      return { retired }
    },
    deleteMemory({ id }) {
      if (!store.memories.has(id)) return { deleted: false }
      const loss: SourceLoss = { derived: new Map(), people: new Set() }
      deleteMemoryRows(store, id, loss)
      store.changed([ChangeKind.MEMORY, id, true], [ChangeKind.PERSON_LINK, id])
      return { deleted: true }
    },
    setMemoryPrivacy({ id, level }) {
      activeMemory(store, id).privacy = { level, basis: 'user', floor: PrivacyLevel.UNSPECIFIED }
      store.changed([ChangeKind.MEMORY, id])
      return {}
    },
    listMemoryRevisions: ({ id }) => ({
      // 从旧到新。
      revisions: (store.memoryRevisions.get(id) ?? []).map((revision) => ({
        memoryId: id,
        text: revision.text,
        attributes: { ...revision.attributes },
        ...optional('section', revision.section),
        status: revision.status,
        changedBy: revision.changedBy,
        changeTime: stamp(revision.changedAt),
      })),
    }),
    listMergedMemories: ({ id }) => ({
      memories: [...store.memories.values()].filter((row) => row.mergedInto === id).map((row) => memoryRecord(store, row)),
    }),
  }
}

export function noteService({ store }: MockWorld): ServiceImpl<typeof NoteService> {
  const find = (id: string) => {
    const row = store.notes.get(id)
    if (!row) throw new ConnectError('note not found', Code.NotFound)
    return row
  }
  const scopeOf = (scope: NoteScope | undefined): NoteRow['scope'] => {
    if (scope?.scope.case === 'category') return { category: scope.scope.value }
    if (scope?.scope.case === 'day') return { day: scope.scope.value }
    throw new ConnectError('the note scope is missing', Code.InvalidArgument)
  }
  const sameScope = (a: NoteRow['scope'], b: NoteRow['scope']) => JSON.stringify(a) === JSON.stringify(b)
  return {
    listNotes({ scope }) {
      const wanted = scopeOf(scope)
      return {
        notes: [...store.notes.values()]
          .filter((row) => sameScope(row.scope, wanted))
          .sort((a, b) => a.position - b.position)
          .map((row) => ({
            id: row.id,
            scope: { scope: 'category' in row.scope ? { case: 'category' as const, value: row.scope.category } : { case: 'day' as const, value: row.scope.day } },
            body: row.body,
            position: row.position,
            origin: row.origin,
            privacyLevel: row.level,
            privacyBasis: row.basis,
            createTime: stamp(row.createdAt),
            updateTime: stamp(row.updatedAt),
            dayDigest: row.origin === 'import:digest',
          })),
      }
    },
    createNote({ scope, body, privacyLevel }) {
      if (body.trim() === '') throw new ConnectError('the note is empty', Code.InvalidArgument)
      const id = store.nextId('note')
      const now = Date.now()
      const own = scopeOf(scope)
      const position = Math.max(-1, ...[...store.notes.values()].filter((row) => sameScope(row.scope, own)).map((row) => row.position)) + 1
      store.notes.set(id, { id, scope: own, body, position, origin: 'user', level: privacyLevel || PrivacyLevel.L1, basis: 'user', createdAt: now, updatedAt: now })
      store.changed([ChangeKind.NOTE, id])
      return { id }
    },
    updateNote({ id, body }) {
      Object.assign(find(id), { body, updatedAt: Date.now() })
      store.changed([ChangeKind.NOTE, id])
      return {}
    },
    deleteNote({ id }) {
      const deleted = store.notes.delete(id)
      if (deleted) store.changed([ChangeKind.NOTE, id, true])
      return { deleted }
    },
    setNotePrivacy({ id, level }) {
      Object.assign(find(id), { level, basis: 'user' })
      store.changed([ChangeKind.NOTE, id])
      return {}
    },
  }
}
