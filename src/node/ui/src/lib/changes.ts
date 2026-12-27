/**
 * Hub 上的变更（amai.v1.StatusService/WatchChanges）变成"哪些查询要重读"。
 *
 * Node 对 Hub 只保持一条流，分发给每个窗口；变更只有种类与标识，不含内容。这里按种类让相关的查询失效，页面不用轮询，
 * 也不用在自己写完之后逐个想起要刷新谁——写入同样会作为变更回来。
 */
import type { QueryClient } from '@tanstack/react-query'
import { AgentService } from '@/gen/amai/node/v1/agent_pb'
import { HubPhase } from '@/gen/amai/node/v1/node_pb'
import { ActivityService } from '@/gen/amai/v1/activity_pb'
import { EvidenceService } from '@/gen/amai/v1/evidence_pb'
import { MemoryService } from '@/gen/amai/v1/memory_pb'
import { ModelAccountService } from '@/gen/amai/v1/model_accounts_pb'
import { NoteService } from '@/gen/amai/v1/note_pb'
import { ObservationService } from '@/gen/amai/v1/observation_pb'
import { PairingService } from '@/gen/amai/v1/pairing_pb'
import { PeopleService } from '@/gen/amai/v1/people_pb'
import { PrivacyService } from '@/gen/amai/v1/privacy_pb'
import { SettingsService } from '@/gen/amai/v1/settings_pb'
import { ChangeKind, StatusService, type Change } from '@/gen/amai/v1/status_pb'
import { forgetImages } from './images'
import { followNodeStatus } from './node-status'
import { invalidate, type QueryScope } from './rpc'
import { watch } from './streams'

/** 每种变更影响哪些查询。没有列出的种类（以后追加的）按全部重读处理。 */
const AFFECTED: Partial<Record<ChangeKind, readonly QueryScope[]>> = {
  // 新的屏幕记录每隔几秒就有一批：检索结果不跟着变（正在看的列表会一直跳动），由屏幕记录页自己决定何时重查。
  [ChangeKind.OBSERVATION]: [ObservationService.method.getLatestObservationTime],
  [ChangeKind.OBSERVATION_PRIVACY]: [ObservationService.method.getObservation, EvidenceService],
  [ChangeKind.ACTIVITY]: [ActivityService, EvidenceService.method.describeEvidence, ObservationService.method.getLatestObservationTime],
  // 人物页里到处引用着记忆：关联的条数、各条的文字与等级。
  [ChangeKind.MEMORY]: [MemoryService, PeopleService],
  [ChangeKind.NOTE]: [NoteService],
  [ChangeKind.PERSON]: [PeopleService],
  [ChangeKind.PERSON_LINK]: [PeopleService],
  [ChangeKind.PERSON_MERGE]: [PeopleService],
  [ChangeKind.GRANT]: [PrivacyService.method.listGrants, AgentService.method.getMemoryAccess],
  [ChangeKind.SETTINGS]: [SettingsService, PrivacyService.method.getRetention, ModelAccountService.method.describeMemoryEngine, StatusService],
  [ChangeKind.DEVICE]: [PairingService, StatusService],
  [ChangeKind.TOMBSTONE]: [ObservationService, ActivityService, MemoryService, PeopleService, NoteService, EvidenceService, PrivacyService.method.getStatistics],
  [ChangeKind.GAP]: [StatusService],
  [ChangeKind.EVIDENCE]: [EvidenceService, PeopleService.method.listPersonSources],
}

export function affectedScopes(changes: readonly Change[]): Set<QueryScope> | 'everything' {
  const scopes = new Set<QueryScope>()
  for (const { kind } of changes) {
    const affected = AFFECTED[kind]
    if (!affected) return 'everything'
    for (const scope of affected) scopes.add(scope)
  }
  return scopes
}

/** 一次记忆生成会连着写很多条：攒一小会儿一起重读。 */
const GATHER_MS = 250

/** 跟着变更，直到 `signal` 取消。每个显示 Hub 内容的窗口调用一次。 */
export function followChanges(client: QueryClient, signal: AbortSignal): void {
  let cursor = ''
  let pending = new Set<QueryScope>()
  let timer: ReturnType<typeof setTimeout> | undefined

  const flush = () => {
    timer = undefined
    const scopes = pending
    pending = new Set()
    void invalidate(client, ...scopes)
  }
  // 断开期间内容没有变过的话，恢复之后变更流上什么也不会来：那时没读到的，由"又连上了"这件事来补读。
  let connected = false
  const unfollow = followNodeStatus(({ hub }) => {
    const before = connected
    connected = hub?.phase === HubPhase.CONNECTED
    if (connected && !before) void client.invalidateQueries({ predicate: ({ state }) => state.status === 'error' })
  })
  signal.addEventListener('abort', () => {
    clearTimeout(timer)
    unfollow()
  })

  void watch(StatusService.method.watchChanges, {
    input: () => ({ cursor }),
    signal,
    onMessage: (message) => {
      cursor = message.nextCursor
      const scopes = message.resetRequired ? 'everything' : affectedScopes(message.changes)
      if (message.changes.some((change) => change.kind === ChangeKind.TOMBSTONE)) forgetImages()
      if (scopes === 'everything') {
        void client.invalidateQueries()
        return
      }
      if (scopes.size === 0) return
      for (const scope of scopes) pending.add(scope)
      timer ??= setTimeout(flush, GATHER_MS)
    },
  })
}
