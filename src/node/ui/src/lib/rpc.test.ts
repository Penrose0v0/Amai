import { Code, ConnectError, createRouterTransport } from '@connectrpc/connect'
import { InfiniteQueryObserver, QueryClient } from '@tanstack/react-query'
import { beforeEach, describe, expect, test, vi } from 'vitest'
import { ObservationService } from '@/gen/amai/v1/observation_pb'
import { NodeService } from '@/gen/amai/node/v1/node_pb'
import { ChangeKind, StatusService } from '@/gen/amai/v1/status_pb'
import { setBackend } from './backend'
import { errorText, HUB_UNREACHABLE, isCancelled, isHubUnreachable, isNotFound, needsPairing } from './errors'
import { createQueryClient } from './query-client'
import { invalidate, rpcPagedQuery, rpcQuery, scopeKey } from './rpc'
import { watch } from './streams'

type Routes = Parameters<typeof createRouterTransport>[0]
const connect = (routes: Routes) => setBackend({ transport: createRouterTransport(routes), imageUrl: String, imageFailure: () => Promise.resolve(null) })

beforeEach(() => connect(() => undefined))

describe('query keys', () => {
  test('contain the request without defaults, so equal requests share a result', () => {
    const search = ObservationService.method.searchObservations
    expect(rpcQuery(search, { keywords: '', bundleIds: ['a'] }).queryKey).toEqual(rpcQuery(search, { bundleIds: ['a'] }).queryKey)
    expect(rpcQuery(search, { bundleIds: ['a'] }).queryKey).not.toEqual(rpcQuery(search, { bundleIds: ['b'] }).queryKey)
    // 64 位整数也能做键。
    const recent = rpcQuery(search, { fromTime: { seconds: 1_764_000_000n } })
    expect(JSON.stringify(recent.queryKey)).toContain('2025-11-24')
  })

  test('are grouped by service and method', async () => {
    const client = new QueryClient()
    const { queryKey } = rpcQuery(ObservationService.method.getObservation, { id: 'x' })
    client.setQueryData(queryKey, undefined)
    client.setQueryData(queryKey, { observation: undefined } as never)
    expect(queryKey.slice(0, 2)).toEqual(scopeKey(ObservationService.method.getObservation))
    await invalidate(client, ObservationService.method.searchObservations)
    expect(client.getQueryState(queryKey)?.isInvalidated).toBe(false)
    await invalidate(client, ObservationService)
    expect(client.getQueryState(queryKey)?.isInvalidated).toBe(true)
  })
})

test('paged queries follow the page tokens until there are no more', async () => {
  const tokens: string[] = []
  connect(({ service }) =>
    service(ObservationService, {
      searchObservations: ({ pageToken }) => {
        tokens.push(pageToken)
        return { nextPageToken: { '': 'two', two: 'three' }[pageToken] ?? '' }
      },
    }),
  )
  const options = rpcPagedQuery(ObservationService.method.searchObservations, (pageToken) => ({ pageToken }), (page) => page.nextPageToken)
  const observer = new InfiniteQueryObserver(new QueryClient(), options)
  const stop = observer.subscribe(() => undefined)
  await vi.waitFor(() => expect(observer.getCurrentResult().isSuccess).toBe(true))
  await observer.fetchNextPage()
  const { hasNextPage } = await observer.fetchNextPage()
  expect(hasNextPage).toBe(false)
  expect(tokens).toEqual(['', 'two', 'three'])
  stop()
})

describe('temporary failures', () => {
  test('are retried, other errors are not', async () => {
    let calls = 0
    let code = Code.Unavailable
    connect(({ service }) =>
      service(ObservationService, {
        getObservation: () => {
          calls += 1
          throw new ConnectError('no', code)
        },
      }),
    )
    vi.useFakeTimers()
    const client = createQueryClient()
    const read = async (id: string) => {
      calls = 0
      const failure = client.fetchQuery({ ...rpcQuery(ObservationService.method.getObservation, { id }), retry: client.getDefaultOptions().queries?.retry }).catch(() => undefined)
      await vi.advanceTimersByTimeAsync(10_000)
      await failure
      return calls
    }
    expect(await read('a')).toBe(3)
    code = Code.NotFound
    expect(await read('b')).toBe(1)
  })
})

describe('watching a stream', () => {
  test('reconnects with growing pauses and starts over after a message', async () => {
    vi.useFakeTimers()
    const attempts: number[] = []
    let succeed = false
    connect(({ service }) =>
      service(StatusService, {
        async *watchChanges() {
          attempts.push(Date.now())
          if (succeed) yield await Promise.resolve({ nextCursor: '1', changes: [{ kind: ChangeKind.GAP }] })
          throw new ConnectError(HUB_UNREACHABLE, Code.Unavailable)
        },
      }),
    )
    const controller = new AbortController()
    void watch(StatusService.method.watchChanges, { input: () => ({}), onMessage: () => undefined, signal: controller.signal })
    await vi.advanceTimersByTimeAsync(4000)
    const pauses = () => attempts.slice(1).map((time, index) => Math.round((time - attempts[index]!) / 100) * 100)
    expect(pauses()).toEqual([500, 1000, 2000])
    succeed = true
    await vi.advanceTimersByTimeAsync(4600)
    expect(pauses().slice(3)).toEqual([4000, 500, 500])

    // 取消之后不再连接。
    controller.abort()
    const total = attempts.length
    await vi.advanceTimersByTimeAsync(60_000)
    expect(attempts).toHaveLength(total)
  })

  test('gives up when this version of the Node has no such stream', async () => {
    vi.useFakeTimers()
    const log = vi.spyOn(console, 'error').mockImplementation(() => undefined)
    let attempts = 0
    connect(({ service }) =>
      service(NodeService, {
        // eslint-disable-next-line require-yield
        async *watchStatus() {
          attempts += 1
          await Promise.resolve()
          throw new ConnectError('unknown method', Code.Unimplemented)
        },
      }),
    )
    void watch(NodeService.method.watchStatus, { input: () => ({}), onMessage: () => undefined, signal: new AbortController().signal })
    await vi.advanceTimersByTimeAsync(60_000)
    expect(attempts).toBe(1)
    expect(log).toHaveBeenCalledOnce()
  })
})

describe('errors', () => {
  test('tell an unreachable Hub apart from a Hub that refuses for now', () => {
    const unreachable = new ConnectError(HUB_UNREACHABLE, Code.Unavailable)
    const busy = new ConnectError('memory engine is starting', Code.Unavailable)
    expect([isHubUnreachable(unreachable), isHubUnreachable(busy), isHubUnreachable(new Error(HUB_UNREACHABLE))]).toEqual([true, false, false])
    expect(errorText(unreachable)).toContain('连不上')
    expect(errorText(busy)).not.toContain('连不上')
  })

  test('are described without the original English message', () => {
    for (const code of Object.values(Code).filter((value): value is Code => typeof value === 'number')) {
      const text = errorText(new ConnectError('internal detail', code))
      expect(text, Code[code]).not.toContain('internal detail')
      expect(text).not.toBe('')
    }
    expect(errorText(new Error('boom'))).toBe('出错了，请重试。')
  })

  test('are recognised by kind', () => {
    expect(needsPairing(new ConnectError('', Code.Unauthenticated))).toBe(true)
    expect(isNotFound(new ConnectError('', Code.NotFound))).toBe(true)
    expect(isCancelled(new ConnectError('', Code.Canceled))).toBe(true)
    expect(isCancelled(new DOMException('', 'AbortError'))).toBe(true)
    expect(isCancelled(new Error('x'))).toBe(false)
  })
})
