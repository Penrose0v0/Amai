/** 长期记忆的写入：历史版本、用户修改的保护、撤下、合并与删除。 */
import { Code, ConnectError } from '@connectrpc/connect'
import { EvidenceRole, EvidenceState, MemoryStatus } from '@/gen/amai/v1/records_pb'
import { targetKey, type DerivedLevel, type MemoryRow, type SourceLoss, type Store } from '../store'

export interface MemoryInput {
  category: string
  section: string | undefined
  text: string
  attributes?: Readonly<Record<string, string>>
  sourceDays?: readonly string[]
  privacy: DerivedLevel
}

export function isUserProtected(row: MemoryRow): boolean {
  return row.origin === 'user' || row.userEditedAt !== undefined || row.confirmedAt !== undefined
}

export function activeMemory(store: Store, id: string): MemoryRow {
  const row = store.memories.get(id)
  if (!row) throw new ConnectError('memory not found', Code.NotFound)
  // 说明与 Hub 相同（src/hub/internal/store/memory.go）：同一个错误码下的几种情况，界面只能从它认出来。
  if (row.mergedInto !== undefined) throw new ConnectError(`memory ${id} was merged into ${row.mergedInto}`, Code.InvalidArgument)
  return row
}

/** 并进别的记忆的，按保留的那条算。 */
export function resolveMemory(store: Store, id: string): MemoryRow | undefined {
  const row = store.memories.get(id)
  return row?.mergedInto === undefined ? row : resolveMemory(store, row.mergedInto)
}

function checkMemory(text: string, section: string | undefined): void {
  if (text.trim() === '') throw new ConnectError('memory text is empty', Code.InvalidArgument)
  if (section === '') throw new ConnectError('section is an empty string; pass nil for no section', Code.InvalidArgument)
}

export function createMemory(store: Store, input: MemoryInput, origin: string, now: number): { row: MemoryRow; existed: boolean } {
  checkMemory(input.text, input.section)
  const existing = [...store.memories.values()].find((row) => row.category === input.category && row.status === MemoryStatus.ACTIVE && row.text === input.text)
  if (existing) return { row: existing, existed: true }
  const row: MemoryRow = {
    id: store.nextId('mem'),
    serial: store.nextSerial(),
    category: input.category,
    section: input.section,
    text: input.text,
    attributes: input.attributes ?? {},
    sourceDays: input.sourceDays ?? [],
    position: nextPosition(store, input.category, input.section),
    status: MemoryStatus.ACTIVE,
    mergedInto: undefined,
    origin,
    confirmedAt: undefined,
    userEditedAt: undefined,
    privacy: input.privacy,
    createdAt: now,
    updatedAt: now,
  }
  store.memories.set(row.id, row)
  return { row, existed: false }
}

function nextPosition(store: Store, category: string, section: string | undefined): number {
  const used = [...store.memories.values()].filter((row) => row.category === category && row.section === section).map((row) => row.position)
  return Math.max(-1, ...used) + 1
}

export interface MemoryChange {
  text?: string
  /** 给出这个键（值可以是 undefined）表示改到别的分区。 */
  section?: string | undefined
  attributes?: Readonly<Record<string, string>>
}

export function updateMemory(store: Store, id: string, change: MemoryChange, author: string, now: number): boolean {
  const row = activeMemory(store, id)
  const text = change.text ?? row.text
  const section = 'section' in change ? change.section : row.section
  checkMemory(text, section)
  const attributes = change.attributes ?? row.attributes
  const sameAttributes = JSON.stringify(Object.entries(attributes).sort()) === JSON.stringify(Object.entries(row.attributes).sort())
  if (text === row.text && section === row.section && sameAttributes) return false
  const duplicate = [...store.memories.values()].find((other) => other !== row && other.category === row.category && other.status === MemoryStatus.ACTIVE && other.text === text)
  if (duplicate) throw new ConnectError(`memory ${duplicate.id} in the same category already has exactly this text; merge the two instead`, Code.InvalidArgument)
  addRevision(store, row, author, now)
  if (section !== row.section) row.position = nextPosition(store, row.category, section)
  Object.assign(row, { text, section, attributes, updatedAt: now })
  if (author === 'user') row.userEditedAt = now
  return true
}

export function confirmMemory(store: Store, id: string, now: number): void {
  activeMemory(store, id).confirmedAt = now
}

export function retireMemory(store: Store, id: string, author: string, now: number): boolean {
  const row = activeMemory(store, id)
  if (row.status === MemoryStatus.RETIRED) return false
  addRevision(store, row, author, now)
  Object.assign(row, { status: MemoryStatus.RETIRED, updatedAt: now })
  if (author === 'user') row.userEditedAt = now
  return true
}

function addRevision(store: Store, row: MemoryRow, changedBy: string, changedAt: number): void {
  const { text, attributes, section, status } = row
  const revisions = store.memoryRevisions.get(row.id) ?? []
  store.memoryRevisions.set(row.id, [...revisions, { text, attributes, section, status, changedBy, changedAt }])
}

/** 把几条并成一条：来源、来源日期、人物都归到保留的那条上。 */
export function mergeMemories(store: Store, keepingId: string, mergingIds: readonly string[], author: string, now: number): void {
  const kept = activeMemory(store, keepingId)
  const keptKey = targetKey({ kind: 'memory', id: kept.id })
  for (const id of mergingIds) {
    const row = activeMemory(store, id)
    addRevision(store, row, author, now)
    const own = store.links.get(keptKey) ?? []
    for (const link of store.links.get(targetKey({ kind: 'memory', id })) ?? []) {
      const known = own.find((other) => targetKey(other.target) === targetKey(link.target))
      if (!known) own.push(link)
      else if (link.role === EvidenceRole.KEY) known.role = EvidenceRole.KEY
    }
    store.links.set(keptKey, own)
    store.links.delete(targetKey({ kind: 'memory', id }))
    const linked = new Set(store.personMemories.filter((link) => link.memoryId === kept.id).map((link) => link.personId))
    store.personMemories = store.personMemories
      .filter((link) => link.memoryId !== id || !linked.has(link.personId))
      .map((link) => (link.memoryId === id ? { ...link, memoryId: kept.id } : link))
    kept.sourceDays = [...new Set([...kept.sourceDays, ...row.sourceDays])].sort()
    Object.assign(row, { status: MemoryStatus.MERGED, mergedInto: kept.id, updatedAt: now })
  }
  kept.updatedAt = now
  if (author === 'user') kept.userEditedAt = now
}

/** 删掉一条记忆与合并进它的记忆；以它们为依据的人物失去这份来源。 */
export function deleteMemoryRows(store: Store, id: string, loss: SourceLoss): void {
  const family = new Set([id])
  for (let size = 0; size !== family.size; ) {
    size = family.size
    for (const row of store.memories.values()) if (row.mergedInto !== undefined && family.has(row.mergedInto)) family.add(row.id)
  }
  for (const source of store.personSources) {
    if (source.target.kind !== 'memory' || !family.has(source.target.id) || source.state !== EvidenceState.VALID) continue
    store.raisePersonFloor(source.personId, store.derivedLevel({ kind: 'memory', id: source.target.id }))
    source.state = EvidenceState.SOURCE_DELETED
    loss.people.add(source.personId)
  }
  store.personMemories = store.personMemories.filter((link) => !family.has(link.memoryId))
  for (const member of family) {
    store.links.delete(targetKey({ kind: 'memory', id: member }))
    store.memoryRevisions.delete(member)
    store.memories.delete(member)
  }
}
