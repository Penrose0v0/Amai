import { create } from '@bufbuild/protobuf'
import { Code, ConnectError, createRouterTransport } from '@connectrpc/connect'
import { QueryClient, QueryObserver } from '@tanstack/react-query'
import { beforeEach, describe, expect, test, vi } from 'vitest'
import { HubPhase, NodeService } from '@/gen/amai/node/v1/node_pb'
import { ActivityService } from '@/gen/amai/v1/activity_pb'
import { MemoryService } from '@/gen/amai/v1/memory_pb'
import { ObservationService } from '@/gen/amai/v1/observation_pb'
import { ChangeKind, ChangeSchema, StatusService, type Change } from '@/gen/amai/v1/status_pb'
import { Cell } from '@/mock/cell'
import { setBackend } from './backend'
import { affectedScopes, followChanges } from './changes'
import { HUB_UNREACHABLE } from './errors'
import { observationImageUrl } from './images'
import { rpcQuery } from './rpc'

const change = (kind: ChangeKind, id = 'x') => create(ChangeSchema, { kind, id })

interface Batch {
  nextCursor: string
  changes?: Change[]
  resetRequired?: boolean
}

/** 一个受控的变更流：每次连接时记下收到的游标，测试决定何时发什么、何时断开。`hub` 是 Node 报告的连接，断开时读不到记忆。 */
function controlledStream() {
  const cursors: string[] = []
  let deliver: ((batch: Batch | ConnectError) => void) | undefined
  const waiting: (Batch | ConnectError)[] = []
  const next = () =>
    new Promise<Batch | ConnectError>((resolve) => {
      const queued = waiting.shift()
      if (queued) resolve(queued)
      else deliver = resolve
    })
  const reads = { activities: 0, memories: 0, observations: 0 }
  const hub = new Cell(HubPhase.CONNECTED)
  setBackend({
    imageUrl: (target) => target,
    imageFailure: () => Promise.resolve(null),
    transport: createRouterTransport(({ service }) => {
      service(StatusService, {
        async *watchChanges({ cursor }) {
          cursors.push(cursor)
          for (;;) {
            const batch = await next()
            if (batch instanceof ConnectError) throw batch
            yield batch
          }
        },
      })
      service(ActivityService, { listDayActivities: () => (++reads.activities, {}) })
      service(MemoryService, {
        getMemory() {
          reads.memories += 1
          if (hub.value !== HubPhase.CONNECTED) throw new ConnectError(HUB_UNREACHABLE, Code.Unavailable)
          return {}
        },
      })
      service(ObservationService, { searchObservations: () => (++reads.observations, {}) })
      service(NodeService, {
        async *watchStatus(_, { signal }) {
          for await (const phase of hub.watch(signal)) yield { status: { hub: { phase } } }
        },
      })
    }),
  })
  const send = async (batch: Batch | ConnectError) => {
    await vi.waitFor(() => expect(deliver ?? waiting.length === 0).toBeTruthy())
    if (deliver) {
      const resolve = deliver
      deliver = undefined
      resolve(batch)
    } else waiting.push(batch)
    await vi.advanceTimersByTimeAsync(1)
  }
  return { cursors, reads, hub, send }
}

beforeEach(() => {
  vi.useFakeTimers()
})

function follow(client: QueryClient) {
  const controller = new AbortController()
  followChanges(client, controller.signal)
  return controller
}

/** 三个正在显示的查询。 */
function show(client: QueryClient) {
  const queries = [
    rpcQuery(ActivityService.method.listDayActivities, { day: '2026-12-04' }),
    rpcQuery(MemoryService.method.getMemory, { id: 'm' }),
    rpcQuery(ObservationService.method.searchObservations, { keywords: 'x' }),
  ]
  for (const query of queries) new QueryObserver(client, { ...(query as object), staleTime: Infinity } as never).subscribe(() => undefined)
}

describe('following changes', () => {
  test('rereads only what a change affects, once for a burst', async () => {
    const { send, reads } = controlledStream()
    const client = new QueryClient()
    const following = follow(client)
    show(client)
    await vi.advanceTimersByTimeAsync(1)
    expect(reads).toEqual({ activities: 1, memories: 1, observations: 1 })

    await send({ nextCursor: '1', changes: [change(ChangeKind.ACTIVITY, 'a')] })
    await send({ nextCursor: '2', changes: [change(ChangeKind.ACTIVITY, 'b'), change(ChangeKind.EVIDENCE)] })
    await vi.advanceTimersByTimeAsync(300)
    expect(reads).toEqual({ activities: 2, memories: 1, observations: 1 })
    following.abort()
  })

  test('does not reread search results when new observations keep arriving', async () => {
    const { send, reads } = controlledStream()
    const client = new QueryClient()
    const following = follow(client)
    show(client)
    await vi.advanceTimersByTimeAsync(1)
    await send({ nextCursor: '1', changes: [change(ChangeKind.OBSERVATION)] })
    await vi.advanceTimersByTimeAsync(300)
    expect(reads.observations).toBe(1)
    following.abort()
  })

  test('rereads everything after a gap, and continues from the last cursor when reconnecting', async () => {
    const { send, reads, cursors } = controlledStream()
    const client = new QueryClient()
    const following = follow(client)
    show(client)
    await vi.advanceTimersByTimeAsync(1)
    await send({ nextCursor: '7', resetRequired: true })
    expect(reads).toEqual({ activities: 2, memories: 2, observations: 2 })

    await send(new ConnectError('restarting', Code.Unavailable))
    await vi.advanceTimersByTimeAsync(600)
    expect(cursors).toEqual(['', '7'])
    following.abort()
  })

  test('reads again what failed once the Hub is back, though nothing changed meanwhile', async () => {
    const { send, reads, hub } = controlledStream()
    const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    const following = follow(client)
    show(client)
    await vi.advanceTimersByTimeAsync(1)
    hub.set(HubPhase.UNREACHABLE)
    await send({ nextCursor: '1', changes: [change(ChangeKind.MEMORY)] })
    await vi.advanceTimersByTimeAsync(300)
    hub.set(HubPhase.CONNECTING)
    await vi.advanceTimersByTimeAsync(1)
    expect(reads).toEqual({ activities: 1, memories: 2, observations: 1 })

    hub.set(HubPhase.CONNECTED)
    await vi.advanceTimersByTimeAsync(1)
    expect(reads).toEqual({ activities: 1, memories: 3, observations: 1 })
    following.abort()
  })

  test('drops shown images when something was deleted', async () => {
    const { send } = controlledStream()
    const following = follow(new QueryClient())
    const before = observationImageUrl('obs', 360)
    await send({ nextCursor: '1', changes: [change(ChangeKind.ACTIVITY)] })
    expect(observationImageUrl('obs', 360)).toBe(before)
    await send({ nextCursor: '2', changes: [change(ChangeKind.TOMBSTONE)] })
    expect(observationImageUrl('obs', 360)).not.toBe(before)
    following.abort()
  })
})

test('a kind this version does not know rereads everything', () => {
  expect(affectedScopes([change(99 as ChangeKind)])).toBe('everything')
  expect(affectedScopes([])).toEqual(new Set())
  for (const kind of Object.values(ChangeKind).filter((value): value is ChangeKind => typeof value === 'number' && value !== ChangeKind.UNSPECIFIED)) {
    expect(affectedScopes([change(kind)]), ChangeKind[kind]).not.toBe('everything')
  }
})
