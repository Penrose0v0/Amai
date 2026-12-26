/** ChatGPT 订阅的登录状态与可用的模型。登录在 Hub 所在的机器上进行，凭据只保存在 Hub 上，界面只看到状态。 */
import { Code, ConnectError } from '@connectrpc/connect'
import { useMutation, useMutationState, useQuery, useQueryClient, type QueryClient } from '@tanstack/react-query'
import { KnownPage, NodeService } from '@/gen/amai/node/v1/node_pb'
import { ModelAccountService, type ChatGPTAccount } from '@/gen/amai/v1/model_accounts_pb'
import { SettingsService } from '@/gen/amai/v1/settings_pb'
import { StatusService } from '@/gen/amai/v1/status_pb'
import { call, invalidate, rpcQuery, scopeKey, stream } from '@/lib/rpc'

/** 等用户在浏览器里完成授权的上限。 */
const SIGN_IN_SECONDS = 300

const ACCOUNT_ACTION = ['chatgpt-account']
type AccountAction = 'sign-in' | 'sign-out'

/** 正在等待浏览器的那次登录。切到别的设置页不打断它，所以不放在组件里。 */
let waiting: AbortController | undefined

const accountQuery = () => rpcQuery(ModelAccountService.method.getChatGPTAccount, {})

/** `enabled` 是选中了这个来源：没有选中时不去读。 */
export function useChatGPTAccount(enabled: boolean) {
  const client = useQueryClient()
  // Hub 不为账号发变更通知：每次打开都重读，登录可能已经失效，或在别的设备上退出了。
  const account = useQuery({ ...accountQuery(), enabled, refetchOnMount: 'always' })
  const models = useQuery({ ...rpcQuery(ModelAccountService.method.listChatGPTModels, {}), enabled: enabled && account.data?.account?.signedIn === true })
  const { mutate } = useMutation({
    mutationKey: ACCOUNT_ACTION,
    /** 返回撤销授权有没有得到确认；登录时没有意义。 */
    mutationFn: async (action: AccountAction) => {
      const revoked = action === 'sign-in' ? await signIn(client) : await signOut(client)
      // 换了账号，能用的模型与助手的状态也可能不同。
      client.removeQueries({ queryKey: scopeKey(ModelAccountService.method.listChatGPTModels) })
      await invalidate(client, SettingsService, StatusService)
      return revoked
    },
  })
  // 从缓存里取而不是从上面的 useMutation：离开这一页再回来时，进行中的登录和它的结果还在。
  const latest = useMutationState({
    filters: { mutationKey: ACCOUNT_ACTION },
    select: ({ state }) => ({ action: state.variables as AccountAction, status: state.status, error: state.error, revoked: state.data as boolean | undefined }),
  }).at(-1)

  return {
    account,
    models,
    latest,
    busy: latest?.status === 'pending',
    signIn: () => mutate('sign-in'),
    signOut: () => mutate('sign-out'),
    cancelSignIn: () => waiting?.abort(),
  }
}

export type ChatGPTAccess = ReturnType<typeof useChatGPTAccount>

async function signIn(client: QueryClient): Promise<boolean> {
  waiting = new AbortController()
  for await (const { event } of stream(ModelAccountService.method.signInChatGPT, { timeoutSeconds: SIGN_IN_SECONDS }, waiting.signal)) {
    if (event.case === 'authorizeUrl') await call(NodeService.method.openExternal, { target: { case: 'url', value: event.value } })
    if (event.case === 'account') {
      setAccount(client, event.value)
      return true
    }
  }
  throw new ConnectError('sign_in_required', Code.Unauthenticated)
}

async function signOut(client: QueryClient): Promise<boolean> {
  const { revoked, account } = await call(ModelAccountService.method.signOutChatGPT, {})
  setAccount(client, account)
  return revoked
}

function setAccount(client: QueryClient, account: ChatGPTAccount | undefined): void {
  if (account) client.setQueryData(accountQuery().queryKey, (current) => current && { ...current, account })
}

/** 看过了欢迎说明。Hub 没有记下时下次打开还会显示，不用告诉用户。 */
export async function markWelcomed(client: QueryClient): Promise<void> {
  client.setQueryData(accountQuery().queryKey, (current) => current?.account && { ...current, account: { ...current.account, needsWelcome: false } })
  try {
    await call(ModelAccountService.method.markChatGPTWelcomed, {})
  } catch (error) {
    console.error('the ChatGPT welcome could not be marked as seen', ConnectError.from(error).code)
  }
}

/** 在浏览器里打开 ChatGPT 设置里管理用量的页面。 */
export async function openUsagePage(): Promise<void> {
  await call(NodeService.method.openExternal, { target: { case: 'page', value: KnownPage.CHATGPT_USAGE } }).catch(() => undefined)
}
