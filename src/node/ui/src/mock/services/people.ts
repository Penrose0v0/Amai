import { Code, ConnectError, type ServiceImpl } from '@connectrpc/connect'
import { PrivacyLevel } from '@/gen/amai/v1/common_pb'
import { IdentifyPeopleResult, PersonMergeStatus, type PeopleService } from '@/gen/amai/v1/people_pb'
import { MemoryStatus, PersonStatus } from '@/gen/amai/v1/records_pb'
import { ChangeKind } from '@/gen/amai/v1/status_pb'
import { createPerson, deletePersonRows, familyOf, linkedMemories, linkMemory, mergedView, mergePeople, ownersOf, resolvePerson, undoMerge, unlinkMemory, updatePerson, writablePerson } from '../domain/people'
import { evidenceLink, memoryRecord, personRecord, stamp } from '../records'
import { keywordsOf, matches, paged, targetKey, type LinkRow, type PersonMergeRow, type PersonRow, type Target } from '../store'
import type { MockWorld } from '../world'
import { pause } from './hub'

export function peopleService(world: MockWorld): ServiceImpl<typeof PeopleService> {
  const { store } = world
  const find = (id: string): PersonRow => {
    const row = resolvePerson(store, id)
    if (!row) throw new ConnectError(`person ${id} not found`, Code.NotFound)
    return row
  }
  const active = () => [...store.people.values()].filter((row) => row.status === PersonStatus.ACTIVE)
  const mergeRecord = (merge: PersonMergeRow) => ({
    id: merge.id,
    keptId: merge.keptId,
    mergedId: merge.mergedId,
    status: merge.status,
    proposedBy: merge.proposedBy,
    ...(merge.reason === undefined ? {} : { reason: merge.reason }),
    createTime: stamp(merge.createdAt),
    ...(merge.resolvedAt === undefined ? {} : { resolveTime: stamp(merge.resolvedAt) }),
  })
  return {
    listPeopleOverview() {
      const people = active().map((row) => {
        const memories = linkedMemories(store, row.id).filter((memory) => memory.status === MemoryStatus.ACTIVE)
        const last = memories.length === 0 ? undefined : Math.max(...memories.map((memory) => memory.updatedAt))
        return { row, count: memories.length, last }
      })
      return {
        people: people
          .sort((a, b) => (b.last ?? b.row.updatedAt) - (a.last ?? a.row.updatedAt) || b.row.serial - a.row.serial)
          .map(({ row, count, last }) => ({ person: personRecord(store, row), memoryCount: count, ...(last === undefined ? {} : { lastMemoryTime: stamp(last) }) })),
      }
    },
    getPerson: ({ id }) => ({ person: personRecord(store, find(id)) }),
    listPersonMemories: ({ personId }) => ({
      memories: linkedMemories(store, find(personId).id)
        .sort((a, b) => b.updatedAt - a.updatedAt || b.serial - a.serial)
        .map((row) => memoryRecord(store, row)),
    }),
    listLinkedPeople({ memoryIds }) {
      const people = memoryIds.map((id) => [id, { people: ownersOf(store, id).map((owner) => personRecord(store, find(owner))) }] as const)
      return { people: Object.fromEntries(people.filter(([, list]) => list.people.length > 0)) }
    },
    listPersonLinks() {
      const ids = new Set(store.personMemories.filter((link) => link.state === 'linked').map((link) => link.memoryId))
      const links = [...ids].map((id) => [id, { personIds: ownersOf(store, id) }] as const)
      return { links: Object.fromEntries(links.filter(([, list]) => list.personIds.length > 0)) }
    },
    listPersonSources({ personId }) {
      const family = new Set(familyOf(store, find(personId).id).map((member) => member.id))
      const seen = new Set<string>()
      return {
        sources: store.personSources
          // 记忆作为来源不在这里：它们在档案的记忆列表里。
          .filter((source) => family.has(source.personId) && source.target.kind !== 'memory')
          .filter((source) => !seen.has(targetKey(source.target)) && seen.add(targetKey(source.target)))
          .sort((a, b) => b.createdAt - a.createdAt || targetKey(a.target).localeCompare(targetKey(b.target)))
          .map((source) => evidenceLink({ ...source, target: source.target as Target, role: 1 } satisfies LinkRow)),
      }
    },
    listPersonRevisions: ({ personId }) => ({
      // 从旧到新，与 Hub 相同。
      revisions: (store.personRevisions.get(find(personId).id) ?? []).map((revision) => ({
        personId,
        displayName: revision.displayName,
        aliases: [...revision.aliases],
        attributes: { ...revision.attributes },
        changedBy: revision.changedBy,
        changeTime: stamp(revision.changedAt),
      })),
    }),
    searchPeople(request) {
      const keywords = keywordsOf(request.keywords)
      const rows = active()
        .filter((row) => {
          const { aliases, attributes } = mergedView(store, row)
          return matches([row.displayName, ...aliases, ...Object.values(attributes)], keywords, request.match)
        })
        .sort((a, b) => b.updatedAt - a.updatedAt || b.serial - a.serial)
      const { page, nextPageToken } = paged(rows, request.pageSize, request.pageToken, 50)
      return { people: page.map((row) => personRecord(store, row)), nextPageToken }
    },
    listPersonMerges: ({ statuses, involving }) => ({
      merges: [...store.merges.values()]
        .filter((merge) => (statuses.length === 0 || statuses.includes(merge.status)) && (involving === undefined || merge.keptId === involving || merge.mergedId === involving))
        .sort((a, b) => Number(b.id - a.id))
        .map(mergeRecord),
    }),
    listMergedProfiles: ({ personId }) => ({
      people: familyOf(store, find(personId).id)
        .slice(1)
        .map((row) => ({ ...personRecord(store, row), aliases: [...row.aliases], attributes: { ...row.attributes }, mergedIds: [] })),
    }),
    createPerson(request) {
      const row = createPerson(
        store,
        {
          displayName: request.displayName,
          aliases: request.aliases,
          attributes: request.attributes,
          privacy: { level: request.privacyLevel || PrivacyLevel.L1, basis: 'user', floor: PrivacyLevel.UNSPECIFIED },
        },
        { memories: request.memoryIds },
        'user',
        Date.now(),
      )
      store.changed([ChangeKind.PERSON, row.id], [ChangeKind.PERSON_LINK, row.id])
      return { person: personRecord(store, row) }
    },
    updatePerson({ id, displayName, aliases, attributes }) {
      const changed = updatePerson(
        store,
        id,
        {
          ...(displayName === undefined ? {} : { displayName }),
          ...(aliases ? { aliases: aliases.values } : {}),
          ...(attributes ? { attributes: attributes.values } : {}),
        },
        'user',
        Date.now(),
      )
      store.changed([ChangeKind.PERSON, id])
      return { changed }
    },
    deletePerson({ id }) {
      const row = resolvePerson(store, id)
      if (!row) return { deleted: false }
      deletePersonRows(store, row.id)
      store.changed([ChangeKind.PERSON, row.id, true], [ChangeKind.PERSON_LINK, row.id])
      return { deleted: true }
    },
    setPersonPrivacy({ id, level }) {
      writablePerson(store, id).privacy = { level, basis: 'user', floor: PrivacyLevel.UNSPECIFIED }
      store.changed([ChangeKind.PERSON, id])
      return {}
    },
    linkPersonMemory({ personId, memoryId }) {
      const result = linkMemory(store, personId, memoryId, 'user', Date.now())
      store.changed([ChangeKind.PERSON_LINK, personId])
      return result
    },
    unlinkPersonMemory({ personId, memoryId }) {
      const unlinked = unlinkMemory(store, personId, memoryId, Date.now())
      store.changed([ChangeKind.PERSON_LINK, personId])
      return { unlinked }
    },
    mergePeople({ keepingId, mergingId, proposalId }) {
      const merge = mergePeople(store, keepingId, mergingId, proposalId, Date.now())
      store.changed([ChangeKind.PERSON, keepingId], [ChangeKind.PERSON, mergingId], [ChangeKind.PERSON_MERGE, String(merge.id)], [ChangeKind.PERSON_LINK, keepingId])
      return { merge: mergeRecord(merge) }
    },
    undoPersonMerge({ mergeId }) {
      const merge = undoMerge(store, mergeId, Date.now())
      store.changed([ChangeKind.PERSON, merge.keptId], [ChangeKind.PERSON, merge.mergedId], [ChangeKind.PERSON_MERGE, String(mergeId)], [ChangeKind.PERSON_LINK, merge.keptId])
      return {}
    },
    rejectPersonMerge({ mergeId }) {
      const merge = store.merges.get(mergeId)
      if (merge?.status !== PersonMergeStatus.PROPOSED) throw new ConnectError(`person_merge ${mergeId} not found`, Code.NotFound)
      Object.assign(merge, { status: PersonMergeStatus.REJECTED, resolvedAt: Date.now() })
      store.changed([ChangeKind.PERSON_MERGE, String(mergeId)])
      return {}
    },
    async identifyPeople(_, context) {
      if (world.identifyPeople) return { result: await world.identifyPeople(context) }
      // 模拟数据里没有模型：稍等一会儿，像真的识别过一遍、没有新的发现。
      await pause(1200, context.signal)
      return { result: IdentifyPeopleResult.COMPLETED }
    },
  }
}
