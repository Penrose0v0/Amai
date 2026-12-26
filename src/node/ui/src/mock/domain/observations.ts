/** 感知数据：写入时去重、检索时把连续的同一屏合并成一条、调整等级、删除一个时间段。 */
import type { PrivacyLevel } from '@/gen/amai/v1/common_pb'
import { EvidenceRole, EvidenceState, MatchMode } from '@/gen/amai/v1/records_pb'
import { ChangeKind } from '@/gen/amai/v1/status_pb'
import { lineBoxes, type Box } from '../screen'
import type { SeedApp } from '../seed/apps'
import { excerpt, matches, targetKey, type BlockRow, type ContextRow, type DerivedRef, type ObservationRow, type SourceLoss, type Store, type Target } from '../store'
import { deleteMemoryRows } from './memories'
import { deletePersonRows, familyOf, linkedMemories, resolvePerson } from './people'

export interface LineInput {
  text: string
  level: PrivacyLevel
  basis: string
  role?: string
  box?: Box
}

export interface ObservationInput extends Omit<ObservationRow, 'context' | 'blocks' | 'axBlocks' | 'axFocus'> {
  context: Omit<ContextRow, 'app'> & { app: SeedApp }
  lines: readonly LineInput[]
  axLines: readonly LineInput[]
  axFocus: number | undefined
}

export function writeObservation(store: Store, { context, lines, axLines, axFocus, ...rest }: ObservationInput, ordinal: number): void {
  const contextKey = `${context.app.bundle}\n${context.title ?? ''}`
  let owner = store.contexts.get(contextKey)
  if (!owner) store.contexts.set(contextKey, (owner = { ...context }))
  const known = new Map([...store.observations.values()].filter((row) => row.context === owner).flatMap((row) => [...row.blocks, ...row.axBlocks].map((block) => [blockKey(block), block] as const)))
  const boxes = lineBoxes(context.app, lines.map((line) => line.text))
  const write = (kind: BlockRow['kind'], input: readonly LineInput[]) =>
    input.map((line, index): BlockRow => {
      const block = {
        kind,
        text: line.text,
        box: line.box ?? boxes[index]!,
        confidence: kind === 'ocr_line' ? 0.99 - ((index * 7 + ordinal) % 16) / 100 : undefined,
        level: line.level,
        basis: line.basis,
        role: line.role,
      }
      const existing = known.get(blockKey(block))
      if (existing) return existing
      const added = { id: BigInt(store.nextSerial()), ...block }
      store.blocks.set(added.id, added)
      return added
    })
  const axBlocks = write('ax_node', axLines)
  store.observations.set(rest.id, {
    ...rest,
    context: owner,
    blocks: write('ocr_line', lines),
    axBlocks,
    axFocus: axFocus === undefined ? undefined : axBlocks[axFocus],
  })
}

const blockKey = (block: Pick<BlockRow, 'kind' | 'text' | 'box'>) => `${block.kind}\n${block.text}\n${block.box.x.toFixed(3)},${block.box.y.toFixed(3)}`

// 检索

/** 同一屏内容隔多久还算同一次停留。 */
const MERGE_GAP = 300_000

export interface ObservationQuery {
  from: number
  to: number
  bundleIds: readonly string[]
  appName: string
  windowTitle: string
  keywords: readonly string[]
  match: MatchMode
}

export interface ObservationHitRow {
  latest: ObservationRow
  firstSeen: number
  lastSeen: number
  count: number
  excerpt: string
}

export function searchObservations(store: Store, query: ObservationQuery): ObservationHitRow[] {
  const runs = new Map<string, ObservationRow[][]>()
  const rows = [...store.observations.values()].filter((row) => row.time >= query.from && row.time <= query.to).sort((a, b) => a.time - b.time)
  for (const row of rows) {
    const { app, title } = row.context
    if (query.bundleIds.length > 0 && !query.bundleIds.includes(app.bundle)) continue
    if (!matches([app.name], query.appName ? [query.appName.toLowerCase()] : [], MatchMode.ALL)) continue
    if (!matches([title], query.windowTitle ? [query.windowTitle.toLowerCase()] : [], MatchMode.ALL)) continue
    if (!matches([app.name, title, ...allText(row)], query.keywords, query.match)) continue
    const key = [row.scope, app.bundle, title, ...row.blocks.map((block) => block.id), ...row.axBlocks.map((block) => block.id)].join('\n')
    const own = runs.get(key) ?? []
    const current = own.at(-1)
    if (current && row.time - current.at(-1)!.time <= MERGE_GAP) current.push(row)
    else own.push([row])
    runs.set(key, own)
  }
  return [...runs.values()]
    .flat()
    .map((run) => {
      const latest = run.at(-1)!
      return { latest, firstSeen: run[0]!.time, lastSeen: latest.time, count: run.length, excerpt: excerpt(allText(latest), query.keywords) }
    })
    .sort((a, b) => b.lastSeen - a.lastSeen || (a.latest.id < b.latest.id ? 1 : -1))
}

function allText(row: ObservationRow): string[] {
  return (row.blocks.length > 0 ? row.blocks : row.axBlocks).map((block) => block.text)
}

/** 数量超过上限时均匀取样，保留第一条与最后一条。 */
export function evenlySampled<T>(items: readonly T[], limit: number): T[] {
  if (items.length <= limit) return [...items]
  if (limit === 1) return [items[Math.floor(items.length / 2)]!]
  const step = (items.length - 1) / (limit - 1)
  return Array.from({ length: limit }, (_, index) => items[Math.round(index * step)]!)
}

// 等级

/** 内容的等级变了，由它继承等级的活动与记忆也跟着变。 */
function privacyChanged(store: Store, observationIds: readonly string[]): void {
  store.changed(...observationIds.map((id) => [ChangeKind.OBSERVATION_PRIVACY, id] as [ChangeKind, string]))
}

export function setBlockLevel(store: Store, blocks: readonly BlockRow[], level: PrivacyLevel): void {
  for (const block of blocks) Object.assign(block, { level, basis: 'user' })
  privacyChanged(store, observationsUsing(store, (row) => blocks.some((block) => row.blocks.includes(block) || row.axBlocks.includes(block))))
}

export function setContextLevel(store: Store, context: ContextRow, field: 'app' | 'title', level: PrivacyLevel): void {
  Object.assign(context, field === 'app' ? { appLevel: level, appBasis: 'user' } : { titleLevel: level, titleBasis: 'user' })
  privacyChanged(store, observationsUsing(store, (row) => row.context === context))
}

/** 整条：应用、标题与全部内容块。 */
export function setObservationLevel(store: Store, row: ObservationRow, level: PrivacyLevel): void {
  row.context.appLevel = level
  row.context.appBasis = 'user'
  if (row.context.title !== undefined) {
    row.context.titleLevel = level
    row.context.titleBasis = 'user'
  }
  setBlockLevel(store, [...row.blocks, ...row.axBlocks], level)
}

function observationsUsing(store: Store, uses: (row: ObservationRow) => boolean): string[] {
  return [...store.observations.values()].filter(uses).map((row) => row.id)
}

// 删除一个时间段

export interface Erasure {
  captures: number
  observations: number
  blocks: number
  deletedActivities: { id: string; text: string }[]
  deletedMemories: { id: string; text: string }[]
  retainedActivities: { id: string; text: string }[]
  retainedMemories: { id: string; text: string }[]
  deletedPeople: { id: string; text: string }[]
}

/** 删除含两端的一段时间里的全部采集，以及只以它们为来源的活动、记忆与人物。 */
export function erase(store: Store, from: number, to: number): Erasure {
  const erasure: Erasure = {
    captures: 0,
    observations: 0,
    blocks: 0,
    deletedActivities: [],
    deletedMemories: [],
    retainedActivities: [],
    retainedMemories: [],
    deletedPeople: [],
  }
  const loss: SourceLoss = { derived: new Map(), people: new Set() }
  const removed = [...store.observations.values()].filter((row) => row.time >= from && row.time <= to)
  const candidates = new Set(removed.flatMap((row) => [...row.blocks, ...row.axBlocks]))
  const remaining = new Set([...store.observations.values()].filter((row) => !removed.includes(row)).flatMap((row) => [...row.blocks, ...row.axBlocks]))
  const orphans = [...candidates].filter((block) => !remaining.has(block))
  store.loseSources([...removed.map((row): Target => ({ kind: 'observation', id: row.id })), ...orphans.map((block): Target => ({ kind: 'block', id: block.id }))], loss)
  for (const row of removed) store.observations.delete(row.id)
  for (const block of orphans) store.blocks.delete(block.id)
  erasure.captures = removed.length
  erasure.observations = removed.length
  erasure.blocks = orphans.length

  // 时间范围完全落在被删时间段里的活动一并删除，不管它有没有来源关联。
  for (const row of [...store.activities.values()].filter((activity) => activity.start >= from && activity.end <= to)) {
    erasure.deletedActivities.push({ id: row.id, text: row.title })
    deleteActivityRow(store, row.id, loss)
  }
  removeUnsupported(store, loss, erasure)
  return erasure
}

export function deleteActivityRow(store: Store, id: string, loss: SourceLoss): void {
  store.loseSources([{ kind: 'activity', id }], loss)
  store.links.delete(targetKey({ kind: 'activity', id }))
  store.activities.delete(id)
}

/** 关键证据全部失效的活动与记忆一并删除（活动在前：它被删之后，引用它的记忆才进入检查的范围），然后是失去全部来源的人物。 */
function removeUnsupported(store: Store, loss: SourceLoss, erasure: Erasure): void {
  const deleted = new Set<string>()
  const pending = () =>
    [...loss.derived.entries()]
      .filter(([key]) => !deleted.has(key))
      .map(([, ref]) => ref)
      .sort((a, b) => (a.kind === b.kind ? (a.id < b.id ? -1 : 1) : a.kind === 'activity' ? -1 : 1))
  const textOf = (ref: DerivedRef) => (ref.kind === 'activity' ? store.activities.get(ref.id)?.title : store.memories.get(ref.id)?.text)

  for (let changed = true; changed; ) {
    changed = false
    for (const ref of pending()) {
      const keys = (store.links.get(targetKey(ref)) ?? []).filter((link) => link.role === EvidenceRole.KEY)
      if (keys.length === 0 || !keys.every((link) => link.state === EvidenceState.SOURCE_DELETED)) continue
      const text = textOf(ref)
      if (ref.kind === 'activity') {
        if (text !== undefined) erasure.deletedActivities.push({ id: ref.id, text })
        deleteActivityRow(store, ref.id, loss)
      } else {
        if (text !== undefined) erasure.deletedMemories.push({ id: ref.id, text })
        deleteMemoryRows(store, ref.id, loss)
      }
      deleted.add(targetKey(ref))
      changed = true
    }
  }
  for (const ref of pending()) {
    const text = textOf(ref)
    if (text !== undefined) (ref.kind === 'activity' ? erasure.retainedActivities : erasure.retainedMemories).push({ id: ref.id, text })
  }
  for (const id of [...loss.people].sort()) {
    const person = resolvePerson(store, id)
    if (!person || person.origin === 'user' || person.userEditedAt !== undefined) continue
    const family = new Set(familyOf(store, person.id).map((member) => member.id))
    const sources = store.personSources.filter((source) => family.has(source.personId))
    if (sources.length === 0 || !sources.every((source) => source.state === EvidenceState.SOURCE_DELETED) || linkedMemories(store, person.id).length > 0) continue
    erasure.deletedPeople.push({ id: person.id, text: person.displayName })
    deletePersonRows(store, person.id)
  }
}
