/** 助手用的 Amai Agent 在这个面板里怎么说：还差什么才能提问，以及由谁回答、在哪里。 */
import { AgentStatus, type AgentState } from '@/gen/amai/node/v1/agent_pb'
import type { Conversation } from '@/gen/amai/node/v1/assistant_pb'
import { backendName, isUsable } from '@/lib/agent'
import { t } from '@/lib/i18n'

/** 还不能提问的原因。暂时连不上不算：对话照样能看，恢复之后接着用。 */
export type Setup =
  | { kind: 'not set up' }
  | { kind: 'disabled' }
  /** 执行层还没有安装或登录。 */
  | { kind: 'backend'; backend: string }

/** 没有结果表示可以提问，或者还不知道（没有收到状态）。 */
export function setupOf(agent: AgentState | undefined, conversation?: Conversation): Setup | undefined {
  switch (agent?.status) {
    case AgentStatus.NOT_SET_UP:
      return { kind: 'not set up' }
    case AgentStatus.DISABLED:
      return { kind: 'disabled' }
  }
  const settings = agent?.settings
  const backend = conversation?.backend || settings?.defaultBackend
  if (settings && backend && !isUsable(settings, backend)) return { kind: 'backend', backend }
  return undefined
}

/** 由谁回答、在哪里，例如 `Claude Code · MacBook Air`。 */
export function agentLabel(agent: AgentState, conversation: Conversation | undefined): string {
  const backend = conversation?.backend || agent.settings?.defaultBackend
  return [backend ? backendName(backend) : '', agent.local ? t('这台 Mac') : agent.place].filter(Boolean).join(' · ')
}
