import { create, toBinary } from '@bufbuild/protobuf'
import { Code } from '@connectrpc/connect'
import { afterEach, beforeEach, expect, test, vi } from 'vitest'
import { GetPreferencesResponseSchema, NodeService } from '@/gen/amai/node/v1/node_pb'
import { setBackend } from '.'
import { needsPairing } from '../errors'
import { call } from '../rpc'
import { createLoopbackBackend } from './loopback'

const request = vi.fn<typeof fetch>()

beforeEach(() => {
  request.mockReset()
  vi.stubGlobal('fetch', request)
})
afterEach(() => {
  vi.unstubAllGlobals()
  history.replaceState(null, '', '/')
})

const answer = () =>
  request.mockImplementation(() =>
    Promise.resolve(
      new Response(toBinary(GetPreferencesResponseSchema, create(GetPreferencesResponseSchema, { preferences: { locale: 'en' } })), {
        headers: { 'content-type': 'application/proto' },
      }),
    ),
  )

test('without a session there is no loopback backend', () => {
  expect(createLoopbackBackend()).toBeUndefined()
})

test('takes the token out of the address and sends it with every call', async () => {
  answer()
  history.replaceState(null, '', '/index.html?node=http://127.0.0.1:4810&lang=en#token=a%2Bb')
  const backend = createLoopbackBackend()!
  setBackend(backend)
  expect(location.hash).toBe('')
  expect(location.search).toContain('lang=en')

  expect((await call(NodeService.method.getPreferences, {})).preferences?.locale).toBe('en')
  const [url, init] = request.mock.calls[0]!
  expect(url).toBe('http://127.0.0.1:4810/amai.node.v1.NodeService/GetPreferences')
  expect(new Headers(init?.headers).get('authorization')).toBe('Bearer a+b')
  expect(backend.imageUrl('obs-1?max_height=360')).toBe('http://127.0.0.1:4810/images/obs-1?max_height=360&token=a%2Bb')
})

test('keeps the session for reloads, unless the mock is asked for', () => {
  history.replaceState(null, '', '/index.html#token=secret')
  expect(createLoopbackBackend()).toBeDefined()
  expect(createLoopbackBackend()?.imageUrl('x?max_height=1')).toContain(`${location.origin}/images/`)
  history.replaceState(null, '', '/index.html?mock')
  expect(createLoopbackBackend()).toBeUndefined()
})

test.each([
  [401, Code.Unauthenticated, /token/],
  [403, Code.PermissionDenied, /does not accept pages/],
])('explains a %i from the development server', async (status, code, message) => {
  request.mockResolvedValue(new Response(null, { status }))
  history.replaceState(null, '', '/index.html#token=stale')
  setBackend(createLoopbackBackend()!)
  const error: unknown = await call(NodeService.method.getPreferences, {}).catch((failure: unknown) => failure)
  expect(error).toMatchObject({ code })
  expect(String(error)).toMatch(message)
  // 开发服务的 401 与"设备没有配对"的错误码相同，说明不同；页面不需要区分，都要重新连接。
  expect(needsPairing(error)).toBe(status === 401)
})

test('reads why an image is missing from the response header', async () => {
  history.replaceState(null, '', '/index.html#token=t')
  const backend = createLoopbackBackend()!
  request.mockResolvedValueOnce(new Response(null, { status: 404, headers: { 'x-amai-image-unavailable': 'withheld' } }))
  expect(await backend.imageFailure('obs?max_height=1', new AbortController().signal)).toBe('withheld')
  request.mockResolvedValueOnce(new Response(null, { status: 200 }))
  expect(await backend.imageFailure('obs?max_height=1', new AbortController().signal)).toBe('stored')
  request.mockResolvedValueOnce(new Response(null, { status: 404 }))
  expect(await backend.imageFailure('obs?max_height=1', new AbortController().signal)).toBeNull()
  request.mockRejectedValueOnce(new TypeError('blocked'))
  expect(await backend.imageFailure('obs?max_height=1', new AbortController().signal)).toBeNull()
})
