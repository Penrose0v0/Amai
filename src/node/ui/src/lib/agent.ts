/** 助手用的 Amai Agent 此刻的状态，以及它的问题怎么说。Node 在变化时发来完整的新状态，不用轮询。 */
import { useSyncExternalStore } from 'react'
import { AgentProblemKind, AgentService, BackendLogin, type AgentProblem, type AgentSettings, type AgentState } from '@/gen/amai/node/v1/agent_pb'
import { t } from './i18n'
import { watch } from './streams'

/** 它在授权表里的主体：对 Hub 来说它也是一个外部 Agent（经 MCP 连接的 amai-agent）。 */
export const AGENT_PRINCIPAL = 'external:mcp:amai-agent'

let state: AgentState | undefined
let following: AbortController | undefined
const listeners = new Set<() => void>()

/** 第一次有人要看时开始跟随，之后一直跟到窗口关闭（与 node-status.ts 相同）。 */
function subscribe(listener: () => void): () => void {
  listeners.add(listener)
  if (!following) {
    following = new AbortController()
    void watch(AgentService.method.watchAgent, {
      input: () => ({}),
      signal: following.signal,
      onMessage: (message) => {
        state = message.state
        for (const listener of listeners) listener()
      },
    })
  }
  return () => listeners.delete(listener)
}

/** 还没有收到第一条时为 undefined。 */
export function useAgentState(): AgentState | undefined {
  return useSyncExternalStore(subscribe, () => state)
}

/** 只给测试用：各个用例之间不共享状态。 */
export function resetAgentState(): void {
  following?.abort()
  following = undefined
  state = undefined
}

/** 执行层的名称。 */
export function backendName(backend: string): string {
  switch (backend) {
    case 'claude':
      return 'Claude Code'
    case 'codex':
      return 'Codex'
    case 'pi':
      return 'Pi'
    default:
      return backend
  }
}

export const AUTO = 'auto'
export const ALLOW_ALL = 'approve-all'

/** 做事之前问到什么程度。用户在 Agent 自己的配置里可以写成别的，照原样显示。 */
export const PERMISSIONS: readonly { value: string; name: () => string; detail: () => string }[] = [
  { value: AUTO, name: () => t('自动'), detail: () => t('由模型判断，它拿不准时问我') },
  { value: 'approve-reads', name: () => t('手动'), detail: () => t('读取直接允许，其余先问我') },
  { value: 'approve-reads+edit', name: () => t('改文件不问'), detail: () => t('在工作目录里修改文件也直接允许') },
  { value: ALLOW_ALL, name: () => t('都不问'), detail: () => t('全部直接允许') },
  { value: 'deny-all', name: () => t('只对话'), detail: () => t('只对话，不做事') },
]

/** 这个执行层可以选的。不能自己判断的，`auto` 与逐次询问相同，不列出来。 */
export function permissionsFor(settings: AgentSettings, backend: string) {
  const judges = settings.backends.some((one) => one.name === backend && one.judges)
  return PERMISSIONS.filter(({ value }) => value !== AUTO || judges)
}

/** 装好了，而且没有发现缺少登录。 */
export function isUsable(settings: AgentSettings, backend: string): boolean {
  return settings.backends.some(({ name, installed, login }) => name === backend && installed && login !== BackendLogin.NONE)
}

/** 出了什么问题。Agent 自己给出的错误：认识的用这里的说法，其余用它的原文。 */
export function agentProblemText(problem: AgentProblem): string {
  switch (problem.kind) {
    case AgentProblemKind.UNREACHABLE:
      return t('连不上 Amai Agent。它所在的机器可能没有开机、睡眠了，或者不在同一个网络。')
    case AgentProblemKind.UNAUTHORIZED:
      return t('Amai Agent 不再接受这台 Mac，需要重新配对。')
    case AgentProblemKind.IDENTITY_MISMATCH:
      return t('这个地址上的不是配对时的 Amai Agent。如果那台机器重装过，请重新配对。')
    case AgentProblemKind.REFUSED:
      return refusalText(problem)
    case AgentProblemKind.MALFORMED:
      return t('Amai Agent 的版本与这个 App 不匹配，请更新。')
    case AgentProblemKind.NOT_BUNDLED:
      return t('这个版本的 Amai 没有附带 Amai Agent。')
    case AgentProblemKind.NOT_STARTED:
      return t('Amai Agent 没有启动：{0}', problem.message)
    case AgentProblemKind.SECRET_STORE:
      return t('没能把 Agent 的令牌保存到钥匙串。')
    case AgentProblemKind.HUB_UNREACHABLE:
      return t('连不上 Amai Hub。')
    case AgentProblemKind.NO_FORWARDER:
      return t('这个版本的 Amai 没有附带 amai-mcp。')
    case AgentProblemKind.NO_NETWORK:
      return t('这台 Mac 没有能让 Agent 连过来的地址，请检查网络。')
    default:
      return t('操作没有完成，请重试。')
  }
}

function refusalText({ code, message }: AgentProblem): string {
  switch (code) {
    case 'busy':
      return t('Agent 正在执行任务，等它结束之后再试。')
    case 'login_required':
      return t('执行层还没有登录，请在设置的「助手」里登录。')
    case 'not_installed':
      return t('执行层还没有安装，请在设置的「助手」里安装。')
    case 'timeout':
      return t('用的时间太长，没有完成。')
    case 'canceled':
      return t('已停止。')
    case 'too_large':
      return t('文件太大了，没有发出。')
    case 'no_file':
      return t('有的文件已经不在了，请重新选择。')
    case 'outdated':
      return t('这个版本的 Amai Agent 还不支持，请先更新它。')
    default:
      return message || t('操作没有完成，请重试。')
  }
}
