/** 人物档案（ADR-0016）：别名与属性、与记忆的关联、合并与撤销。 */
import { Code, ConnectError } from '@connectrpc/connect'
import { PrivacyLevel } from '@/gen/amai/v1/common_pb'
import { PersonMergeStatus } from '@/gen/amai/v1/people_pb'
import { EvidenceState, MemoryStatus, PersonStatus } from '@/gen/amai/v1/records_pb'
import { folded, higher, type DerivedLevel, type MemoryRow, type PersonMergeRow, type PersonRow, type Store, type Target } from '../store'
import { resolveMemory } from './memories'

/** 名字相同与否：不分大小写、全角半角与空格。 */
const nameKey = (name: string) => folded(name).replace(/\s+/g, '')

/** 去掉首尾的空白，中间连续的并成一个空格。 */
const cleanName = (name: string) => name.trim().replace(/\s+/g, ' ')

export function cleanAliases(aliases: readonly string[], displayName: string): string[] {
  const seen = new Set([nameKey(displayName)])
  return aliases.map(cleanName).filter((alias) => {
    const key = nameKey(alias)
    if (key === '' || seen.has(key)) return false
    seen.add(key)
    return true
  })
}

// 上限与说明文字都与 Hub 相同（internal/store/person.go）：界面按说明里的原因告诉用户怎么改。长度按用户看到的字符数。

const LIMITS = { name: 120, aliases: 20, attributes: 20, attributeKey: 40, attributeValue: 400 }
const segmenter = new Intl.Segmenter()
const lengthOf = (text: string) => [...segmenter.segment(text)].length

function invalidWrite(reason: string, code = Code.InvalidArgument): ConnectError {
  return new ConnectError(`invalid write: ${reason}`, code)
}

function validName(raw: string): string {
  const name = cleanName(raw)
  if (name === '') throw invalidWrite('person name is empty')
  if (lengthOf(name) > LIMITS.name) throw invalidWrite('person name is too long')
  return name
}

function validAliases(raw: readonly string[], displayName: string): string[] {
  const aliases = cleanAliases(raw, displayName)
  if (aliases.length > LIMITS.aliases) throw invalidWrite('too many aliases')
  if (aliases.some((alias) => lengthOf(alias) > LIMITS.name)) throw invalidWrite('an alias is too long')
  return aliases
}

function validAttributes(raw: Readonly<Record<string, string>>): Record<string, string> {
  const entries = Object.entries(raw)
    .map(([key, value]) => [key.trim().toLowerCase(), value.trim()] as const)
    .filter(([key, value]) => key !== '' && value !== '')
  if (entries.some(([key, value]) => lengthOf(key) > LIMITS.attributeKey || lengthOf(value) > LIMITS.attributeValue)) throw invalidWrite('a person attribute is too long')
  const attributes = Object.fromEntries(entries)
  if (Object.keys(attributes).length > LIMITS.attributes) throw invalidWrite('too many person attributes')
  return attributes
}

// 读取

/** 已经并入别的档案的，按保留的那份算。 */
export function resolvePerson(store: Store, id: string): PersonRow | undefined {
  const row = store.people.get(id)
  return row?.mergedInto === undefined ? row : resolvePerson(store, row.mergedInto)
}

/** 保留的那份在前，后面是并入它的旧档案。 */
export function familyOf(store: Store, id: string): PersonRow[] {
  const kept = store.people.get(id)
  if (!kept) return []
  return [kept, ...[...store.people.values()].filter((row) => row.mergedInto === id).sort((a, b) => a.serial - b.serial)]
}

/** 界面看到的样子：旧档案的名字、别名与属性并在一起。 */
export function mergedView(store: Store, row: PersonRow): { aliases: string[]; attributes: Record<string, string>; mergedIds: string[]; level: PrivacyLevel } {
  const members = familyOf(store, row.id).slice(1)
  const aliases = [...row.aliases, ...members.flatMap((member) => [member.displayName, ...member.aliases])]
  const attributes = Object.assign({}, ...[...members].reverse().map((member) => member.attributes), row.attributes) as Record<string, string>
  return { aliases: cleanAliases(aliases, row.displayName), attributes, mergedIds: members.map((member) => member.id), level: personLevel(store, row) }
}

export function personLevel(store: Store, row: PersonRow): PrivacyLevel {
  if (row.privacy.basis !== 'inherited') return row.privacy.level
  const family = familyOf(store, row.id)
  const ids = new Set(family.map((member) => member.id))
  const floor = family.reduce((level, member) => higher(level, member.privacy.basis === 'inherited' ? member.privacy.floor : member.privacy.level), PrivacyLevel.UNSPECIFIED)
  return store.personSources
    .filter((source) => ids.has(source.personId) && source.state === EvidenceState.VALID)
    .reduce((level, { target }) => higher(level, target.kind === 'memory' ? store.derivedLevel({ kind: 'memory', id: target.id }) : store.targetLevel(target)), floor)
}

/** 名下的记忆：旧档案名下的也算，用户解除过的不算。 */
export function linkedMemories(store: Store, personId: string): MemoryRow[] {
  const family = new Set(familyOf(store, personId).map((member) => member.id))
  const links = store.personMemories.filter((link) => family.has(link.personId))
  const rejected = new Set(links.filter((link) => link.state === 'rejected').map((link) => link.memoryId))
  const linked = new Set(links.filter((link) => link.state === 'linked' && !rejected.has(link.memoryId)).map((link) => link.memoryId))
  return [...linked].map((id) => store.memories.get(id)).filter((row) => row !== undefined).filter((row) => row.status !== MemoryStatus.MERGED)
}

/** 一条记忆关联到的人物（被并入的按保留的那份计）。 */
export function ownersOf(store: Store, memoryId: string): string[] {
  const links = store.personMemories.filter((link) => link.memoryId === memoryId).sort((a, b) => a.createdAt - b.createdAt)
  const ownerOf = (id: string) => store.people.get(id)?.mergedInto ?? id
  const rejected = new Set(links.filter((link) => link.state === 'rejected').map((link) => ownerOf(link.personId)))
  return [...new Set(links.map((link) => ownerOf(link.personId)))].filter((id) => !rejected.has(id) && store.people.has(id))
}

// 写入

/** 合并的几个方法把"不能写"报成 FAILED_PRECONDITION，其余的是 INVALID_ARGUMENT，由 `code` 给出。 */
export function writablePerson(store: Store, id: string, code = Code.InvalidArgument): PersonRow {
  const row = store.people.get(id)
  if (!row) throw new ConnectError(`person ${id} not found`, Code.NotFound)
  if (row.mergedInto !== undefined) throw invalidWrite(`person ${id} was merged into ${row.mergedInto}`, code)
  return row
}

export interface PersonInput {
  displayName: string
  aliases?: readonly string[]
  attributes?: Readonly<Record<string, string>>
  privacy: DerivedLevel
}

export function createPerson(store: Store, input: PersonInput, links: { sources?: readonly Target[]; memories?: readonly string[] }, origin: string, now: number): PersonRow {
  const displayName = validName(input.displayName)
  const aliases = validAliases(input.aliases ?? [], displayName)
  const attributes = validAttributes(input.attributes ?? {})
  const row: PersonRow = {
    id: store.nextId('person'),
    serial: store.nextSerial(),
    displayName,
    aliases,
    attributes,
    status: PersonStatus.ACTIVE,
    mergedInto: undefined,
    origin,
    userEditedAt: undefined,
    privacy: input.privacy,
    createdAt: now,
    updatedAt: now,
  }
  store.people.set(row.id, row)
  const addSource = (target: Target | { kind: 'memory'; id: string }) => store.personSources.push({ personId: row.id, target, state: EvidenceState.VALID, createdBy: origin, createdAt: now })
  for (const target of links.sources ?? []) addSource(target)
  for (const memory of links.memories ?? []) {
    linkMemory(store, row.id, memory, origin, now)
    // 新建时给出的记忆同时是这份档案的来源。
    addSource({ kind: 'memory', id: memory })
  }
  return row
}

export interface PersonChange {
  displayName?: string
  aliases?: readonly string[]
  attributes?: Readonly<Record<string, string>>
}

export function updatePerson(store: Store, id: string, change: PersonChange, author: string, now: number): boolean {
  const row = writablePerson(store, id)
  const displayName = change.displayName === undefined ? row.displayName : validName(change.displayName)
  // 先校验再动手：有一处不符合要求时什么都不改。
  if (change.aliases) validAliases(change.aliases, displayName)
  const members = familyOf(store, id).slice(1)
  const before = JSON.stringify([row.displayName, row.aliases, row.attributes, members.map((member) => [member.aliases, member.attributes])])

  // 界面给出的是合并之后看到的整份：来自旧档案的部分留在旧档案自己那里，删掉的从它那里删掉。
  let aliases = change.aliases ?? [...row.aliases, ...(nameKey(displayName) === nameKey(row.displayName) ? [] : [row.displayName])]
  let attributes = change.attributes ? validAttributes(change.attributes) : { ...row.attributes }
  const inherited = new Set<string>()
  const revision = { displayName: row.displayName, aliases: row.aliases, attributes: row.attributes, changedBy: author, changedAt: now }
  for (const member of members) {
    inherited.add(nameKey(member.displayName))
    if (change.aliases) {
      const kept = new Set(change.aliases.map(nameKey))
      member.aliases = member.aliases.filter((alias) => kept.has(nameKey(alias)))
      for (const alias of member.aliases) inherited.add(nameKey(alias))
    }
    if (change.attributes) {
      member.attributes = Object.fromEntries(Object.entries(member.attributes).filter(([key]) => row.attributes[key] !== undefined || attributes[key] !== undefined))
      const own = member.attributes
      attributes = Object.fromEntries(Object.entries(attributes).filter(([key, value]) => row.attributes[key] !== undefined || own[key] !== value))
    }
  }
  if (change.aliases) aliases = aliases.filter((alias) => !inherited.has(nameKey(alias)))
  aliases = cleanAliases(aliases, displayName)
  Object.assign(row, { displayName, aliases, attributes })
  const after = JSON.stringify([row.displayName, row.aliases, row.attributes, members.map((member) => [member.aliases, member.attributes])])
  if (after === before) return false
  store.personRevisions.set(id, [...(store.personRevisions.get(id) ?? []), revision])
  row.updatedAt = now
  if (author === 'user') row.userEditedAt = now
  return true
}

export function deletePersonRows(store: Store, id: string): void {
  const family = new Set(familyOf(store, id).map((member) => member.id))
  for (const member of family) {
    store.people.delete(member)
    store.personRevisions.delete(member)
  }
  store.personMemories = store.personMemories.filter((link) => !family.has(link.personId))
  store.personSources = store.personSources.filter((source) => !family.has(source.personId))
  for (const merge of [...store.merges.values()]) if (family.has(merge.keptId) || family.has(merge.mergedId)) store.merges.delete(merge.id)
}

export function linkMemory(store: Store, personId: string, memoryId: string, author: string, now: number): { alreadyLinked: boolean } {
  const person = writablePerson(store, personId)
  const memory = resolveMemory(store, memoryId)
  if (!memory) throw new ConnectError('memory not found', Code.NotFound)
  if (linkedMemories(store, person.id).includes(memory)) return { alreadyLinked: true }
  const family = new Set(familyOf(store, person.id).map((member) => member.id))
  store.personMemories = store.personMemories.filter((link) => link.memoryId !== memory.id || !family.has(link.personId))
  store.personMemories.push({ personId: person.id, memoryId: memory.id, state: 'linked', createdBy: author, createdAt: now })
  return { alreadyLinked: false }
}

export function unlinkMemory(store: Store, personId: string, memoryId: string, now: number): boolean {
  const person = writablePerson(store, personId)
  if (!linkedMemories(store, person.id).some((memory) => memory.id === memoryId)) return false
  const family = new Set(familyOf(store, person.id).map((member) => member.id))
  store.personMemories = store.personMemories.filter((link) => link.memoryId !== memoryId || !family.has(link.personId))
  store.personMemories.push({ personId: person.id, memoryId, state: 'rejected', createdBy: 'user', createdAt: now })
  return true
}

// 合并

const between = (a: string, b: string) => (merge: PersonMergeRow) => (merge.keptId === a && merge.mergedId === b) || (merge.keptId === b && merge.mergedId === a)

export function proposeMerge(store: Store, keptId: string, mergedId: string, reason: string, author: string, now: number): void {
  const id = BigInt(store.nextSerial())
  store.merges.set(id, { id, keptId, mergedId, status: PersonMergeStatus.PROPOSED, proposedBy: author, reason, createdAt: now, resolvedAt: undefined, reparented: [] })
}

export function mergePeople(store: Store, keepingId: string, mergingId: string, proposalId: bigint, now: number): PersonMergeRow {
  const kept = writablePerson(store, keepingId, Code.FailedPrecondition)
  const merged = writablePerson(store, mergingId, Code.FailedPrecondition)
  if (kept === merged) throw invalidWrite('a person cannot be merged into itself', Code.FailedPrecondition)
  const level = personLevel(store, merged)
  const reparented = familyOf(store, merged.id).slice(1)
  for (const member of reparented) member.mergedInto = kept.id
  Object.assign(merged, { status: PersonStatus.MERGED, mergedInto: kept.id, updatedAt: now })
  kept.updatedAt = now
  // 保留的那份等级是给定的：被并入那份更高时抬到同样的等级。
  if (kept.privacy.basis !== 'inherited') kept.privacy.level = higher(kept.privacy.level, level)
  const proposal = store.merges.get(proposalId)
  const row: PersonMergeRow = {
    id: proposal?.status === PersonMergeStatus.PROPOSED ? proposal.id : BigInt(store.nextSerial()),
    keptId: kept.id,
    mergedId: merged.id,
    status: PersonMergeStatus.MERGED,
    proposedBy: proposal?.proposedBy ?? 'user',
    reason: proposal?.reason,
    createdAt: proposal?.createdAt ?? now,
    resolvedAt: now,
    reparented: reparented.map((member) => member.id),
  }
  // 这一对之间其余待确认的建议已经没有意义。
  for (const other of [...store.merges.values()]) if (other.status === PersonMergeStatus.PROPOSED && between(kept.id, merged.id)(other)) store.merges.delete(other.id)
  store.merges.set(row.id, row)
  return row
}

export function undoMerge(store: Store, id: bigint, now: number): PersonMergeRow {
  const merge = store.merges.get(id)
  if (merge?.status !== PersonMergeStatus.MERGED) throw new ConnectError(`person_merge ${id} not found`, Code.NotFound)
  const merged = store.people.get(merge.mergedId)
  if (merged?.mergedInto === undefined) throw invalidWrite(`person ${merge.mergedId} is no longer merged`, Code.FailedPrecondition)
  const kept = store.people.get(merged.mergedInto)
  Object.assign(merged, { status: PersonStatus.ACTIVE, mergedInto: undefined, updatedAt: now })
  for (const old of merge.reparented) {
    const member = store.people.get(old)
    if (member?.status === PersonStatus.MERGED) member.mergedInto = merged.id
  }
  if (kept) kept.updatedAt = now
  Object.assign(merge, { status: PersonMergeStatus.UNDONE, resolvedAt: now })
  return merge
}

