/** 助手此刻能不能用。不能用时要分清：没有连上 Hub，与没有选好模型，用户要做的事完全不同。 */
import { HubPhase, IssueAction, IssueKind, type HubConnection, type NodeStatus } from '@/gen/amai/node/v1/node_pb'
import { AssistantReadiness, type GetSettingsResponse, type MemoryModelSettings, ModelSource } from '@/gen/amai/v1/settings_pb'
import { useHubSettings } from '@/lib/hub-settings'
import { t } from '@/lib/i18n'
import { modelFailureText } from '@/lib/model-failures'
import { useNodeStatus } from '@/lib/node-status'
import { modelLabel, providerName, sendsDataElsewhere } from '@/windows/settings/pages/model/config'
import { issueText } from '@/windows/settings/shared/issue-text'

export type Availability =
  /** 设置还没有读到，先不下结论。 */
  | { state: 'unknown' }
  | { state: 'ready' }
  | { state: 'disconnected'; reason: string; waiting: boolean; remedies: readonly Remedy[] }
  | { state: 'setup'; title: string; reason: string }

/** 没有连上时用户能做的事。等一会儿就好的没有。 */
export type Remedy = 'retry' | 'relaunch' | 'downloads' | 'devices' | 'settings'

/** 标题下面显示的模型，以及内容会不会离开这台设备。 */
export interface ModelInUse {
  label: string
  elsewhere: boolean
  explanation: string
}

export function useAvailability(): { availability: Availability; model: ModelInUse | undefined } {
  const status = useNodeStatus()
  const { data, isError } = useHubSettings()
  return { availability: availabilityOf(status, data, isError), model: modelInUse(data?.settings?.assistant?.model, status?.hub) }
}

export function availabilityOf(status: NodeStatus | undefined, response: GetSettingsResponse | undefined, unreadable = false): Availability {
  const problem = status && connectionProblem(status)
  if (problem) return problem
  // 读不到设置时不拦着：能不能回答由 Hub 决定，问了会说明原因。
  if (!response) return { state: unreadable ? 'ready' : 'unknown' }
  return modelProblem(response) ?? { state: 'ready' }
}

/** 与 Hub 的连接有没有问题。问题与办法由 Node 给出，和系统菜单里说的一致。 */
function connectionProblem(status: NodeStatus): Availability | undefined {
  const { hub } = status
  const issue = status.issues.find(({ kind }) => {
    // 连着时也可能有一条：那边太旧，收不下这台设备的记录。回答问题不受影响。
    if (kind === IssueKind.HUB_CONNECTION) return hub?.phase !== HubPhase.CONNECTED
    return kind === IssueKind.STARTUP || kind === IssueKind.HUB_PROCESS
  })
  if (issue) {
    const remedies = issue.actions.flatMap((action): Remedy[] => {
      switch (action) {
        case IssueAction.RELAUNCH:
          return ['relaunch']
        case IssueAction.OPEN_DOWNLOADS:
          return ['downloads']
        case IssueAction.OPEN_DEVICES:
          return ['devices']
        default:
          return []
      }
    })
    return {
      state: 'disconnected',
      reason: issueText(issue, status).message,
      waiting: isWaiting(hub),
      remedies: hub?.phase === HubPhase.UNREACHABLE && hub.remote ? ['retry', ...remedies] : remedies,
    }
  }
  if (hub?.phase !== HubPhase.CONNECTING) return undefined
  return { state: 'disconnected', reason: t('正在连接…'), waiting: true, remedies: [] }
}

/** 自己会好的：正在启动、接管数据、升级数据库。 */
function isWaiting(hub: HubConnection | undefined): boolean {
  switch (hub?.phase) {
    case HubPhase.CONNECTING:
    case HubPhase.ADOPTING:
    case HubPhase.UPGRADING_DATABASE:
    case HubPhase.RESTARTING:
      return true
    default:
      return false
  }
}

function modelProblem({ settings, assistantStatus }: GetSettingsResponse): Availability | undefined {
  const model = settings?.assistant?.model
  if (!isChosen(model) || assistantStatus?.readiness === AssistantReadiness.NO_MODEL) {
    return { state: 'setup', title: t('先为助手选择一个模型'), reason: t('还没有选择 Agent 模型。请在设置的「助手」中选择。') }
  }
  const title = t('助手还没有准备好')
  switch (assistantStatus?.readiness) {
    case AssistantReadiness.READY:
      return undefined
    case AssistantReadiness.UNAVAILABLE:
      return { state: 'setup', title, reason: modelFailureText({ kind: assistantStatus.failureKind, detail: assistantStatus.failureDetail }, providerName(model.provider)) }
    default:
      // 没有给出结论时按设置判断：发到别处的先要用户确认过。
      if (assistantStatus?.readiness !== AssistantReadiness.CLOUD_NOT_ACKNOWLEDGED && (settings?.assistant?.cloudAcknowledged || !sendsDataElsewhere(model))) return undefined
      return { state: 'setup', title, reason: t('所选模型在云端运行。请先在设置的「助手」中确认发送范围。') }
  }
}

function isChosen(model: MemoryModelSettings | undefined): model is MemoryModelSettings {
  return model !== undefined && model.source !== ModelSource.UNSPECIFIED
}

function modelInUse(model: MemoryModelSettings | undefined, hub: HubConnection | undefined): ModelInUse | undefined {
  if (!isChosen(model)) return undefined
  const elsewhere = sendsDataElsewhere(model)
  const local = () => (hub?.remote ? t('模型服务运行在「{0}」上：内容只发送到那台设备。', hub.name) : t('本机的模型服务：内容不离开这台 Mac。'))
  return {
    label: modelLabel(model),
    elsewhere,
    explanation: elsewhere ? t('云端模型：对话内容、屏幕上下文和检索到的记忆会发送给该服务。') : local(),
  }
}
