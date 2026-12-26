import { Code, ConnectError, createRouterTransport } from '@connectrpc/connect'
import { QueryClient } from '@tanstack/react-query'
import { expect, onTestFinished, test, vi } from 'vitest'
import { NodeService } from '@/gen/amai/node/v1/node_pb'
import { setBackend } from './backend'
import { formatDate } from './format'
import { locale, setLocale } from './i18n'
import { followPreferences } from './preferences'
import { rpcQuery } from './rpc'

test('a language chosen in another window is used here, and kept when the preferences cannot be read', async () => {
  let stored: string | undefined = 'en'
  setBackend({
    imageUrl: (target) => target,
    imageFailure: () => Promise.resolve(null),
    transport: createRouterTransport(({ service }) => {
      service(NodeService, {
        getPreferences() {
          if (!stored) throw new ConnectError('the node is quitting', Code.Unavailable)
          return { preferences: { locale: stored, formatLocale: `${stored}-GB-u-ca-gregory-hc-h23` } }
        },
      })
    }),
  })
  await setLocale('zh-Hans')
  const client = new QueryClient()
  followPreferences(client)
  const anotherWindow = new BroadcastChannel('amai-preferences')
  onTestFinished(() => anotherWindow.close())

  anotherWindow.postMessage('changed')
  await vi.waitFor(() => expect(locale()).toBe('en'))
  expect(formatDate(new Date(2026, 11, 4))).toBe('4 Dec 2026')
  // 设置页里的选择也跟着换。
  expect(client.getQueryData(rpcQuery(NodeService.method.getPreferences, {}).queryKey)?.preferences?.locale).toBe('en')

  stored = undefined
  const warned = vi.spyOn(console, 'warn').mockImplementation(() => undefined)
  anotherWindow.postMessage('changed')
  await vi.waitFor(() => expect(warned).toHaveBeenCalledOnce())
  expect(locale()).toBe('en')
})
