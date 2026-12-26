/**
 * 模拟的 Hub 里的内容：感知数据、活动、记忆、笔记、人物与来源关联，都在内存里，刷新页面就恢复原样。
 *
 * 这里放各类内容共用的规则（等级的继承、来源失效、变更记录、关键词匹配），写入各类内容的规则在 domain/ 里。
 * 行为以 Hub 为准（与 macOS 版的隔离预览 AmaiPreviewStore 相同）：页面在模拟数据上看到的结果，换成真的 Hub 之后不应改变。
 */
import { PrivacyLevel } from '@/gen/amai/v1/common_pb'
import type { PersonMergeStatus } from '@/gen/amai/v1/people_pb'
import type { MemoryStatus, PersonStatus } from '@/gen/amai/v1/records_pb';
import { EvidenceRole, EvidenceState, MatchMode } from '@/gen/amai/v1/records_pb'
import type { ChangeKind } from '@/gen/amai/v1/status_pb'
import type { Box } from './screen'
import type { SeedApp } from './seed/apps'
import { Cell } from './cell'

export type ImageState = 'stored' | 'none' | 'withheld' | 'expired'

export interface ContextRow {
  app: SeedApp
  title: string | undefined
  appLevel: PrivacyLevel
  appBasis: string
  titleLevel: PrivacyLevel
  titleBasis: string
}

/** 内容块去重之后只存一份：几条屏幕记录引用同一块时，调整等级对它们一起生效。 */
export interface BlockRow {
  id: bigint
  kind: 'ocr_line' | 'ax_node'
  text: string
  box: Box
  confidence: number | undefined
  level: PrivacyLevel
  basis: string
  role: string | undefined
}

export interface ObservationRow {
  id: string
  time: number
  scope: 'window' | 'app'
  context: ContextRow
  blocks: readonly BlockRow[]
  axBlocks: readonly BlockRow[]
  axFocus: BlockRow | undefined
  trigger: string
  idleSeconds: number
  keyIdleSeconds: number
  image: ImageState
  redactionCount: number
  truncated: boolean
}

/** 活动、记忆与人物的等级：自己给定的，或由来源继承（`basis` 是 inherited，`floor` 是下限）。 */
export interface DerivedLevel {
  level: PrivacyLevel
  basis: string
  floor: PrivacyLevel
}

export interface ActivityRow {
  id: string
  serial: number
  day: string
  start: number
  end: number
  title: string
  summary: string
  category: string
  apps: readonly string[]
  confidence: number | undefined
  origin: string
  userEditedAt: number | undefined
  privacy: DerivedLevel
  topics: { categories: readonly string[]; byUser: boolean } | undefined
  createdAt: number
  updatedAt: number
}

export interface MemoryRow {
  id: string
  serial: number
  category: string
  section: string | undefined
  text: string
  attributes: Readonly<Record<string, string>>
  sourceDays: readonly string[]
  position: number
  status: MemoryStatus
  mergedInto: string | undefined
  origin: string
  confirmedAt: number | undefined
  userEditedAt: number | undefined
  privacy: DerivedLevel
  createdAt: number
  updatedAt: number
}

export interface MemoryRevisionRow {
  text: string
  attributes: Readonly<Record<string, string>>
  section: string | undefined
  status: MemoryStatus
  changedBy: string
  changedAt: number
}

export interface NoteRow {
  id: string
  scope: { category: string } | { day: string }
  body: string
  position: number
  origin: string
  level: PrivacyLevel
  basis: string
  createdAt: number
  updatedAt: number
}

export interface PersonRow {
  id: string
  serial: number
  displayName: string
  aliases: readonly string[]
  attributes: Readonly<Record<string, string>>
  status: PersonStatus
  mergedInto: string | undefined
  origin: string
  userEditedAt: number | undefined
  privacy: DerivedLevel
  createdAt: number
  updatedAt: number
}

export interface PersonRevisionRow {
  displayName: string
  aliases: readonly string[]
  attributes: Readonly<Record<string, string>>
  changedBy: string
  changedAt: number
}

export interface PersonMergeRow {
  id: bigint
  keptId: string
  mergedId: string
  status: PersonMergeStatus
  proposedBy: string
  reason: string | undefined
  createdAt: number
  resolvedAt: number | undefined
  /** 合并之前就已经并在被合并那份名下的旧档案：撤销时要还给它。 */
  reparented: readonly string[]
}

export type Target = { kind: 'activity'; id: string } | { kind: 'observation'; id: string } | { kind: 'block'; id: bigint }

export interface LinkRow {
  target: Target
  role: EvidenceRole
  state: EvidenceState
  createdBy: string
  createdAt: number
}

export interface PersonMemoryRow {
  personId: string
  memoryId: string
  /** rejected：用户解除过的关联，自动流程不能再接上。 */
  state: 'linked' | 'rejected'
  createdBy: string
  createdAt: number
}

export interface PersonSourceRow {
  personId: string
  target: Target | { kind: 'memory'; id: string }
  state: EvidenceState
  createdBy: string
  createdAt: number
}

export type DerivedRef = { kind: 'activity' | 'memory'; id: string }

export const targetKey = (target: Target | { kind: 'memory'; id: string }): string => `${target.kind}:${target.id}`

/** 分类过的等级里取高的那个；未分类（0）不影响另一个。 */
export const higher = (a: PrivacyLevel, b: PrivacyLevel): PrivacyLevel => Math.max(a, b)

export interface ChangeBatch {
  changes: { kind: ChangeKind; id: string; deleted: boolean }[]
  resetRequired: boolean
}

/** 失去来源、需要检查是否还站得住的内容。 */
export interface SourceLoss {
  derived: Map<string, DerivedRef>
  people: Set<string>
}

export class Store {
  readonly contexts = new Map<string, ContextRow>()
  readonly blocks = new Map<bigint, BlockRow>()
  readonly observations = new Map<string, ObservationRow>()
  readonly activities = new Map<string, ActivityRow>()
  readonly memories = new Map<string, MemoryRow>()
  readonly memoryRevisions = new Map<string, MemoryRevisionRow[]>()
  readonly notes = new Map<string, NoteRow>()
  readonly people = new Map<string, PersonRow>()
  readonly personRevisions = new Map<string, PersonRevisionRow[]>()
  readonly merges = new Map<bigint, PersonMergeRow>()
  personMemories: PersonMemoryRow[] = []
  personSources: PersonSourceRow[] = []
  /** 活动与记忆的来源，键是 `kind:id`。 */
  readonly links = new Map<string, LinkRow[]>()
  /** 最近一批变更；界面经 WatchChanges 收到。 */
  readonly changes = new Cell<ChangeBatch>({ changes: [], resetRequired: true })
  #serial = 0

  nextSerial(): number {
    this.#serial += 1
    return this.#serial
  }

  nextId(prefix: string): string {
    return `${prefix}-${String(this.nextSerial()).padStart(6, '0')}`
  }

  /** 一次写入产生的变更。调用方写完之后再通知，界面读到的就是新的内容。 */
  changed(...changes: [kind: ChangeKind, id: string, deleted?: boolean][]): void {
    this.changes.set({ changes: changes.map(([kind, id, deleted = false]) => ({ kind, id, deleted })), resetRequired: false })
  }

  /** 一份互不影响的拷贝：删除之前的预览在它上面真的删一遍。 */
  clone(): Store {
    const { contexts, blocks, observations, activities, memories, memoryRevisions, notes, people, personRevisions, merges, personMemories, personSources, links } = this
    return Object.assign(
      new Store(),
      structuredClone({ contexts, blocks, observations, activities, memories, memoryRevisions, notes, people, personRevisions, merges, personMemories, personSources, links }),
    )
  }

  // 等级

  observationLevel(row: ObservationRow): PrivacyLevel {
    return [...row.blocks, ...row.axBlocks].reduce((level, block) => higher(level, block.level), higher(row.context.appLevel, row.context.titleLevel))
  }

  targetLevel(target: Target): PrivacyLevel {
    switch (target.kind) {
      case 'activity':
        return this.derivedLevel(target)
      case 'observation': {
        const row = this.observations.get(target.id)
        return row ? this.observationLevel(row) : PrivacyLevel.UNSPECIFIED
      }
      case 'block':
        return this.blocks.get(target.id)?.level ?? PrivacyLevel.UNSPECIFIED
    }
  }

  /** 继承来的等级是下限与全部有效的关键证据里最高的。 */
  derivedLevel(ref: DerivedRef): PrivacyLevel {
    const privacy = (ref.kind === 'activity' ? this.activities : this.memories).get(ref.id)?.privacy
    if (!privacy) return PrivacyLevel.UNSPECIFIED
    if (privacy.basis !== 'inherited') return privacy.level
    return (this.links.get(targetKey(ref)) ?? [])
      .filter((link) => link.role === EvidenceRole.KEY && link.state === EvidenceState.VALID)
      .reduce((level, link) => higher(level, this.targetLevel(link.target)), privacy.floor)
  }

  /** 引用这一块的最早的那条屏幕记录。 */
  firstObservationOf(block: BlockRow): ObservationRow | undefined {
    let first: ObservationRow | undefined
    for (const row of this.observations.values()) {
      if ((row.blocks.includes(block) || row.axBlocks.includes(block)) && (!first || row.time < first.time)) first = row
    }
    return first
  }

  exists(target: Target): boolean {
    if (target.kind === 'activity') return this.activities.has(target.id)
    if (target.kind === 'observation') return this.observations.has(target.id)
    return this.blocks.has(target.id)
  }

  // 来源

  addLinks(source: DerivedRef, targets: readonly { target: Target; role: EvidenceRole }[], createdBy: string, createdAt: number): void {
    const key = targetKey(source)
    const rows = [...(this.links.get(key) ?? [])]
    for (const { target, role } of targets) {
      if (!this.exists(target)) throw new Error(`the source ${targetKey(target)} of ${key} does not exist`)
      if (rows.some((row) => targetKey(row.target) === targetKey(target))) continue
      rows.push({ target, role, state: EvidenceState.VALID, createdBy, createdAt })
    }
    this.links.set(key, rows)
  }

  /**
   * 指向这些终点的关联标成"来源已删除"。失去的证据的等级并进下限：派生内容的等级保持失效前的值，不因来源消失而降低。
   * 要在终点被删之前调用，等级才算得出来。
   */
  loseSources(targets: readonly Target[], loss: SourceLoss): void {
    const lost = new Set(targets.map(targetKey))
    for (const source of this.personSources) {
      if (source.state !== EvidenceState.VALID || !lost.has(targetKey(source.target))) continue
      if (source.target.kind !== 'memory') this.raisePersonFloor(source.personId, this.targetLevel(source.target))
      source.state = EvidenceState.SOURCE_DELETED
      loss.people.add(source.personId)
    }
    for (const [key, rows] of this.links) {
      const [kind, id] = [key.slice(0, key.indexOf(':')) as DerivedRef['kind'], key.slice(key.indexOf(':') + 1)]
      for (const row of rows) {
        if (row.state !== EvidenceState.VALID || !lost.has(targetKey(row.target))) continue
        loss.derived.set(key, { kind, id })
        const privacy = (kind === 'activity' ? this.activities : this.memories).get(id)?.privacy
        if (privacy && row.role === EvidenceRole.KEY) privacy.floor = higher(privacy.floor, this.targetLevel(row.target))
        row.state = EvidenceState.SOURCE_DELETED
      }
    }
  }

  raisePersonFloor(personId: string, level: PrivacyLevel): void {
    const person = this.people.get(personId)
    if (person) person.privacy.floor = higher(person.privacy.floor, level)
  }
}

// 关键词

/** 比较时不分大小写与全角半角。 */
export const folded = (text: string): string => text.normalize('NFKC').toLowerCase()

export const keywordsOf = (keywords: string): string[] => folded(keywords).split(/\s+/).filter(Boolean)

/** 没有关键词时全部命中。 */
export function matches(texts: readonly (string | undefined)[], keywords: readonly string[], mode: MatchMode): boolean {
  if (keywords.length === 0) return true
  const text = folded(texts.filter(Boolean).join('\n'))
  return mode === MatchMode.ANY ? keywords.some((word) => text.includes(word)) : keywords.every((word) => text.includes(word))
}

const EXCERPT_LIMIT = 200

/** 命中的那一行居中，前后带上相邻的行，总长有上限。 */
export function excerpt(lines: readonly string[], keywords: readonly string[]): string {
  if (lines.length === 0) return ''
  const hit = keywords.length === 0 ? 0 : Math.max(0, lines.findIndex((line) => keywords.some((word) => folded(line).includes(word))))
  let lower = hit
  let upper = hit
  let length = lines[hit]!.length
  while (length < EXCERPT_LIMIT && (upper < lines.length - 1 || (keywords.length > 0 && lower > 0))) {
    if (upper < lines.length - 1) {
      upper += 1
      length += lines[upper]!.length + 3
    }
    if (length < EXCERPT_LIMIT && lower > 0 && keywords.length > 0) {
      lower -= 1
      length += lines[lower]!.length + 3
    }
  }
  const text = lines.slice(lower, upper + 1).join(' ⏎ ')
  if (text.length <= EXCERPT_LIMIT) return (lower > 0 ? '…' : '') + text + (upper < lines.length - 1 ? '…' : '')
  const at = keywords.reduce((found, word) => (found >= 0 ? found : folded(text).indexOf(word)), -1)
  if (at < 0) return text.slice(0, EXCERPT_LIMIT) + '…'
  const start = Math.max(0, at - EXCERPT_LIMIT / 2)
  const end = Math.min(text.length, start + EXCERPT_LIMIT)
  return (start > 0 ? '…' : '') + text.slice(start, end) + (end < text.length ? '…' : '')
}

/** 分页：`page_token` 是下一页的起点。契约里 0 取默认值。 */
export function paged<T>(items: readonly T[], pageSize: number, pageToken: string, fallback = 20): { page: T[]; nextPageToken: string } {
  const start = pageToken === '' ? 0 : Number(pageToken)
  const end = start + Math.min(500, pageSize || fallback)
  return { page: items.slice(start, end), nextPageToken: end < items.length ? String(end) : '' }
}
