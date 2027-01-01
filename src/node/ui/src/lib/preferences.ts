/**
 * 这台设备的偏好（界面语言、登录时打开、快捷键）。
 *
 * 界面语言影响每个窗口：在设置里改了之后，这个窗口立即换掉文字，再告诉其他窗口去重读。
 */
import { useMutation, useQuery, useQueryClient, type QueryClient } from '@tanstack/react-query'
import { NodeService, type Preferences } from '@/gen/amai/node/v1/node_pb'
import { matchLocale, setLocale } from './i18n'
import { call, rpcMutation, rpcQuery } from './rpc'

const query = () => rpcQuery(NodeService.method.getPreferences, {})

/** 这个窗口用来通知其他窗口的那一个。一个对象收不到自己发出的消息：刚改了偏好的窗口不会再去读一遍。 */
let peers: BroadcastChannel | undefined

const speak = ({ locale, formatLocale }: Preferences) => setLocale(matchLocale(locale), formatLocale)

/** 启动时用：读出语言并换上。读不到时按系统的语言，不挡住窗口。 */
export async function applyPreferredLocale(): Promise<void> {
  let preferences: Preferences | undefined
  try {
    preferences = (await call(NodeService.method.getPreferences, {}, { timeoutMs: 3000 })).preferences
  } catch (error) {
    console.error('preferences are not available, using the system language', error)
  }
  await (preferences ? speak(preferences) : setLocale(matchLocale(navigator.language)))
}

export function usePreferences(): Preferences | undefined {
  return useQuery(query()).data?.preferences
}

/** 修改偏好：只给出要改的项。 */
export function useUpdatePreferences() {
  const client = useQueryClient()
  return useMutation({
    ...rpcMutation(NodeService.method.updatePreferences),
    onSuccess: async ({ preferences }) => {
      if (!preferences) return
      client.setQueryData(query().queryKey, (current) => current && { ...current, preferences })
      await speak(preferences)
      peers?.postMessage('changed')
    },
  })
}

/** 别的窗口改了偏好时跟着换；读不到新的就保持现在的样子。每个窗口启动时调用一次。 */
export function followPreferences(client: QueryClient): void {
  const reread = async () => {
    const { preferences } = await client.fetchQuery({ ...query(), staleTime: 0 })
    if (preferences) await speak(preferences)
  }
  peers = new BroadcastChannel('amai-preferences')
  peers.addEventListener('message', () => {
    reread().catch((error: unknown) => console.warn('could not follow the preferences changed in another window', error))
  })
}
