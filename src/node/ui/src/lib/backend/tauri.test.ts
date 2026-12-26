/**
 * 应用内的通路对着一个假的外壳测试：外壳一侧按约定的帧格式收发，后面接真的 Connect 服务端，所以测到的是真实的协议字节。
 */
import { create, type MessageInitShape } from '@bufbuild/protobuf'
import { Code, ConnectError, createConnectRouter, type ConnectRouter } from '@connectrpc/connect'
import { createFetchHandler } from '@connectrpc/connect/protocol'
import { afterEach, beforeEach, describe, expect, test, vi } from 'vitest'
import { NodeService, PreferencesSchema, Window, type WatchNavigationResponseSchema } from '@/gen/amai/node/v1/node_pb'
import { ObservationService } from '@/gen/amai/v1/observation_pb'
import { setBackend } from '.'
import { HUB_UNREACHABLE, isHubUnreachable } from '../errors'
import { setPlatform } from '../platform'
import { call, stream } from '../rpc'
import { createTauriBackend } from './tauri'

interface Invocation {
  path: string
  id: string
  headers: Record<string, string>
}

interface Shell {
  calls: Invocation[]
  cancelled: string[]
  /** 换掉外壳的行为：返回坏的帧、拒绝调用。 */
  override?: (command: string) => Promise<unknown>
}

function installShell(routes: (router: ConnectRouter) => void): Shell {
  const router = createConnectRouter()
  routes(router)
  const handlers = new Map(router.handlers.map((handler) => [handler.requestPath, createFetchHandler(handler)]))
  const callbacks = new Map<number, (message: unknown) => void>()
  const running = new Map<string, AbortController>()
  const shell: Shell = { calls: [], cancelled: [] }

  const node = async (body: Uint8Array<ArrayBuffer>, headers: Record<string, string>) => {
    const { 'x-amai-path': path = '', 'x-amai-id': id = '', 'x-amai-headers': requestHeaders = '', 'x-amai-channel': channel } = headers
    shell.calls.push({ path, id, headers: JSON.parse(requestHeaders) as Record<string, string> })
    const controller = new AbortController()
    running.set(id, controller)
    const handler = handlers.get(path)
    if (!handler) throw new Error(`unexpected call: ${path}`)
    const response = await handler(new Request(new URL(path, 'http://node.invalid'), { method: 'POST', headers: JSON.parse(requestHeaders) as HeadersInit, body }))
    const head = { status: response.status, headers: Object.fromEntries(response.headers) }
    if (channel === undefined) return frame(head, await response.arrayBuffer())

    const deliver = callbacks.get(Number(channel.replace('__CHANNEL__:', '')))
    let index = 0
    const send = (message: ArrayBuffer) => deliver?.({ index: index++, message })
    send(frame(head))
    const reader = response.body!.getReader()
    controller.signal.addEventListener('abort', () => void reader.cancel())
    for (;;) {
      const { done, value } = await reader.read()
      if (done || controller.signal.aborted) break
      send(value.slice().buffer)
    }
    if (!controller.signal.aborted) send(new ArrayBuffer(0))
    return null
  }

  vi.stubGlobal('__TAURI_INTERNALS__', {
    invoke: async (command: string, args: unknown, options?: { headers: Record<string, string> }) => {
      if (shell.override) return shell.override(command)
      if (command === 'node_cancel') {
        const { id } = args as { id: string }
        shell.cancelled.push(id)
        running.get(id)?.abort()
        return null
      }
      return node(args as Uint8Array<ArrayBuffer>, options!.headers)
    },
    transformCallback: (callback: (message: unknown) => void) => {
      const id = callbacks.size + 1
      callbacks.set(id, callback)
      return id
    },
    unregisterCallback: (id: number) => callbacks.delete(id),
  })
  return shell
}

function frame(head: unknown, body = new ArrayBuffer(0)): ArrayBuffer {
  const json = new TextEncoder().encode(JSON.stringify(head))
  const bytes = new Uint8Array(4 + json.length + body.byteLength)
  new DataView(bytes.buffer).setUint32(0, json.length, true)
  bytes.set(json, 4)
  bytes.set(new Uint8Array(body), 4 + json.length)
  return bytes.buffer
}

type Navigation = AsyncIterable<MessageInitShape<typeof WatchNavigationResponseSchema>>
const MAIN = { destination: { case: 'mainDefault' as const, value: {} } }
const navigation = (signal?: AbortSignal) => stream(NodeService.method.watchNavigation, { window: Window.MAIN }, signal)

beforeEach(() => setBackend(createTauriBackend()))
afterEach(() => vi.unstubAllGlobals())

describe('unary calls', () => {
  test('carry the path, the Connect headers and binary messages', async () => {
    const shell = installShell(({ service }) =>
      service(NodeService, { getPreferences: () => ({ preferences: create(PreferencesSchema, { locale: 'ja' }) }) }),
    )
    const { preferences } = await call(NodeService.method.getPreferences, {})
    expect(preferences?.locale).toBe('ja')
    expect(shell.calls).toHaveLength(1)
    expect(shell.calls[0]).toMatchObject({
      path: '/amai.node.v1.NodeService/GetPreferences',
      headers: { 'content-type': 'application/proto', 'connect-protocol-version': '1' },
    })
  })

  test('report the error of the Hub, and tell it apart from an unreachable Hub', async () => {
    let message = 'the memory engine is busy'
    installShell(({ service }) =>
      service(ObservationService, {
        getObservation: () => {
          throw new ConnectError(message, Code.Unavailable)
        },
      }),
    )
    const failure = () => call(ObservationService.method.getObservation, { id: 'x' }).catch((error: unknown) => error)
    const busy = await failure()
    expect(busy).toBeInstanceOf(ConnectError)
    expect((busy as ConnectError).rawMessage).toBe(message)
    expect(isHubUnreachable(busy)).toBe(false)
    message = HUB_UNREACHABLE
    expect(isHubUnreachable(await failure())).toBe(true)
  })

  test('are cancelled in the Node when nobody waits for them any more', async () => {
    const shell = installShell(({ service }) => service(NodeService, { getPreferences: () => new Promise(() => undefined) }))
    const controller = new AbortController()
    const pending = call(NodeService.method.getPreferences, {}, { signal: controller.signal }).catch((error: unknown) => error)
    await vi.waitFor(() => expect(shell.calls).toHaveLength(1))
    controller.abort()
    expect(((await pending) as ConnectError).code).toBe(Code.Canceled)
    expect(shell.cancelled).toEqual([shell.calls[0]?.id])
  })

  test('fail when the shell refuses or answers with something else', async () => {
    const shell = installShell(() => undefined)
    shell.override = () => Promise.reject(new Error('the window is not allowed to call the node'))
    await expect(call(NodeService.method.getPreferences, {})).rejects.toThrow('not allowed')
    shell.override = () => Promise.resolve(new Uint8Array([200, 0, 0, 0, 1, 2]).buffer)
    await expect(call(NodeService.method.getPreferences, {})).rejects.toThrow('malformed')
  })
})

describe('streams', () => {
  test('deliver each message as it is written and end normally', async () => {
    const gate = Promise.withResolvers<void>()
    installShell(({ service }) =>
      service(NodeService, {
        async *watchNavigation(): Navigation {
          yield MAIN
          await gate.promise
          yield { destination: { case: 'activityDay', value: { day: '2026-12-04' } } }
        },
      }),
    )
    const messages = navigation()
    expect((await messages.next()).value?.destination.case).toBe('mainDefault')
    gate.resolve()
    expect((await messages.next()).value?.destination).toMatchObject({ case: 'activityDay', value: { day: '2026-12-04' } })
    expect((await messages.next()).done).toBe(true)
  })

  test('report an error that arrives after some messages', async () => {
    installShell(({ service }) =>
      service(NodeService, {
        async *watchNavigation(): Navigation {
          yield await Promise.resolve(MAIN)
          throw new ConnectError('restarting', Code.Unavailable)
        },
      }),
    )
    const seen: unknown[] = []
    const reading = (async () => {
      for await (const message of navigation()) seen.push(message)
    })()
    await expect(reading).rejects.toMatchObject({ code: Code.Unavailable })
    expect(seen).toHaveLength(1)
  })

  test('are cancelled in the Node when the page stops listening', async () => {
    const shell = installShell(({ service }) =>
      service(NodeService, {
        async *watchNavigation(): Navigation {
          yield MAIN
          await new Promise(() => undefined)
        },
      }),
    )
    const controller = new AbortController()
    const messages = navigation(controller.signal)
    await messages.next()
    const next = messages.next().catch((error: unknown) => error)
    controller.abort()
    expect(((await next) as ConnectError).code).toBe(Code.Canceled)
    await vi.waitFor(() => expect(shell.cancelled).toEqual([shell.calls[0]?.id]))
  })

  test('are cancelled in the Node when the reader leaves early', async () => {
    const shell = installShell(({ service }) =>
      service(NodeService, {
        async *watchNavigation(): Navigation {
          yield MAIN
          await new Promise(() => undefined)
        },
      }),
    )
    for await (const { destination } of navigation()) {
      expect(destination.case).toBe('mainDefault')
      break
    }
    await vi.waitFor(() => expect(shell.cancelled).toEqual([shell.calls[0]?.id]))
  })

  test('that the shell cannot open are errors', async () => {
    const shell = installShell(() => undefined)
    shell.override = () => Promise.reject(new Error('the node is stopping'))
    await expect(navigation().next()).rejects.toThrow('stopping')
  })
})

test('images come from the custom protocol of each system', () => {
  expect(createTauriBackend().imageUrl('obs-1?max_height=360')).toBe('amai-image://localhost/obs-1?max_height=360')
  setPlatform('windows')
  expect(createTauriBackend().imageUrl('obs-1?max_height=360')).toBe('http://amai-image.localhost/obs-1?max_height=360')
})
