/**
 * 需要用户知道的问题写成什么样。Node 只给出种类与细节；同一份问题也显示在系统菜单里，第一句话与那里一致
 * （src/node/app/strings/source.json）。
 */
import {
  ConfigRule,
  ConfigUnit,
  HubFailure,
  HubPhase,
  IssueAction,
  IssueKind,
  RecordingState,
  type ConfigProblem,
  type HubConnection,
  type Issue,
  type NodeStatus,
} from '@/gen/amai/node/v1/node_pb'
import { t } from '@/lib/i18n'

export interface IssueText {
  message: string
  /** 光看第一句还不知道怎么办时的补充。 */
  notes: readonly string[]
}

export function issueText(issue: Issue, status: NodeStatus): IssueText {
  if (issue.kind === IssueKind.CONFIG) return configText(issue, status)
  const outdated = issue.kind === IssueKind.HUB_CONNECTION ? outdatedSideText(status) : undefined
  return { message: issueMessage(issue, status.hub), notes: outdated ? [outdated] : [] }
}

function issueMessage({ kind, detail }: Issue, hub: HubConnection | undefined): string {
  switch (kind) {
    case IssueKind.STARTUP:
      return t('初始化失败：{0}', detail)
    case IssueKind.SCREEN_RECORDING_PERMISSION:
      return t('需要屏幕录制权限才能记录。在系统设置中允许后，需要重新启动 Amai 才会生效')
    case IssueKind.CAPTURE_FAILING:
      return t('截图连续失败{0}，稍后会自动重试', detail && t('（{0}）', detail))
    case IssueKind.MODEL_NOT_CONFIGURED:
      return t('还没有选择记忆模型，暂时无法生成记忆')
    case IssueKind.MODEL_NOT_CONFIRMED:
      return t('记忆模型还没有确认发送范围，暂时无法生成记忆')
    case IssueKind.MODEL_UNAVAILABLE:
      return t('记忆模型现在不可用，暂时无法生成记忆')
    case IssueKind.GENERATION_FAILING:
      return t('生成记忆连续失败，稍后会自动重试')
    case IssueKind.HUB_PROCESS:
      return hub ? localHubText(hub) : t('连不上 Amai Hub。')
    case IssueKind.HUB_CONNECTION:
      return hub ? remoteHubText(hub) : t('连不上 Amai Hub。')
    case IssueKind.HOT_KEY:
      return t('无法注册 {0}：可能已被其他应用占用，请换一个组合。', detail)
    default:
      return t('Amai 遇到了问题')
  }
}

/** 这台设备自己的 Hub 出了什么事。 */
function localHubText(hub: HubConnection): string {
  switch (hub.phase) {
    case HubPhase.ADOPTING:
      return t('正在把现有的记录交给 Amai Hub，完成之前暂时看不到记忆。')
    case HubPhase.UPGRADING_DATABASE:
      return t('正在升级数据库（{0}%），完成之前暂时看不到记忆。现在退出的话，下次要从头再来。', hub.progressPercent)
    case HubPhase.RESTARTING:
      return t('连不上 Amai Hub。{0}', t('正在重新启动（第 {0} 次）。', hub.attempt))
    case HubPhase.INCOMPATIBLE:
      return t('连不上 Amai Hub。{0}', t('Hub 的版本（{0}）与这个 App 不兼容。', hub.hubVersion))
    case HubPhase.FAILED:
      if (hub.failure === HubFailure.LEGACY_DATA) {
        return t('这台 Mac 上有 Amai v0.2 的记忆还没有迁移。这个版本不再包含迁移工具：请先安装 Amai v0.3，打开它完成迁移，然后再升级到这个版本。你的数据没有任何改动。')
      }
      return hub.failure === HubFailure.UNSPECIFIED ? t('连不上 Amai Hub。') : t('连不上 Amai Hub。{0}', hubFailureText(hub.failure))
    default:
      return t('连不上 Amai Hub。')
  }
}

function hubFailureText(failure: HubFailure): string {
  switch (failure) {
    case HubFailure.MISSING_EXECUTABLE:
      return t('安装不完整，请重新安装 Amai。')
    case HubFailure.ADOPTION:
      return t('接管现有数据没有完成，数据保持原样。')
    case HubFailure.DATABASE_IN_USE:
      return t('主数据库正被其他程序使用（另一个 Amai 或外部 MCP 客户端），退出它们后重新启动 Amai。')
    case HubFailure.DATABASE_UPGRADE:
      return t('升级数据库没有完成，数据保持原样。重新启动 Amai 会再试一次。')
    case HubFailure.DISK_SPACE:
      return t('磁盘空间不够升级数据库，数据保持原样。腾出空间后重新启动 Amai。')
    default:
      return t('Hub 拒绝启动。')
  }
}

/** 到另一台设备上的 Hub 的连接出了什么事。设备页也用它说明。 */
export function remoteHubText(hub: HubConnection): string {
  switch (hub.phase) {
    case HubPhase.NEEDS_PAIRING:
      return t('「{0}」上的 Amai Hub 不再接受这台 Mac，需要重新配对。', hub.name)
    case HubPhase.IDENTITY_CHANGED:
      return t('这个地址上的不是配对时的 Amai Hub。如果那台 Mac 重装过 Amai，请重新配对。')
    case HubPhase.INCOMPATIBLE:
      return t('Hub 的版本（{0}）与这个 App 不兼容。', hub.hubVersion)
    case HubPhase.CONNECTED:
      // 连着还要说明的只有一种情况：那边太旧（needsUpdate）。
      return t('「{0}」上的 Amai 版本太旧，还收不下这台 Mac 的记录。记录先保存在这台 Mac 上，那边更新之后自动补传。', hub.name)
    default:
      return t('连不上「{0}」上的 Amai Hub。屏幕记录先保存在这台 Mac 上，连上之后自动补传。', hub.name)
  }
}

/**
 * 与另一台设备上的 Hub 版本不兼容时，要更新的是哪一边：两边的版本号一起递增，旧的那一边还不认识新的协议。从版本号看不出来时
 * 不说，指错了会让人白忙。
 */
export function outdatedSideText({ hub, appVersion }: NodeStatus): string | undefined {
  if (hub?.phase !== HubPhase.INCOMPATIBLE || !hub.hubVersion || !appVersion) return undefined
  const order = new Intl.Collator('en', { numeric: true }).compare(hub.hubVersion, appVersion)
  if (order === 0) return undefined
  return order < 0 ? t('那台 Mac 上的 Amai 版本太旧，请先更新。') : t('这台 Mac 上的 Amai 版本太旧，请先更新。')
}

/** 整个文件都读不出来时，出问题的那一项写的是文件名。 */
const WHOLE_FILE = 'config.json'

/** 读不出来的是不是包括"不记录的内容"。这时 Node 不会自己开始记录：宁可少记，也不记下用户排除过的内容。 */
export function losesExclusions({ kind, configProblems }: Issue): boolean {
  return kind === IssueKind.CONFIG && configProblems.some(({ item }) => item === WHOLE_FILE || /^exclusions(\.|$)/.test(item))
}

function configText(issue: Issue, status: NodeStatus): IssueText {
  const items = issue.configProblems.map(({ item }) => item)
  const wholeFile = items.includes(WHOLE_FILE)
  const notes = issue.configProblems.flatMap((problem) => allowedText(problem) ?? [])
  notes.push(wholeFile ? t('原文件没有改动。') : t('其余的设置照常使用，原文件没有改动。'))
  if (losesExclusions(issue)) {
    notes.push(
      status.recording?.state === RecordingState.PAUSED
        ? t('不记录的内容没有完整读出来，所以 Amai 不会自动开始记录。请改好配置文件后重新启动；或者先在「感知」里核对不记录的内容，再自己点「继续」。')
        : t('现在按默认的名单排除：你在配置文件里另外排除的应用与窗口仍然会被记录。'),
    )
  }
  return { message: wholeFile ? t('配置文件读不出来，全部使用了默认值。') : t('配置文件里有不能用的值，已使用默认值：{0}', items.join(', ')), notes }
}

/** 这一项可以写什么，数值照配置文件里的写法。 */
function allowedText({ item, rule, values, unit }: ConfigProblem): string | undefined {
  const inUnit = (text: string) => (unit === ConfigUnit.SECONDS ? t('{0} 秒', text) : unit === ConfigUnit.BYTES ? t('{0} 字节', text) : text)
  const [first = '', second = ''] = values
  switch (rule) {
    case ConfigRule.ONE_OF:
      return t('{0} 只能是 {1}。', item, inUnit(values.join(t('、'))))
    case ConfigRule.BETWEEN:
      return t('{0} 必须在 {1} 到 {2} 之间。', item, first, inUnit(second))
    case ConfigRule.ABOVE_UP_TO:
      return t('{0} 必须大于 {1} 且不超过 {2}。', item, first, inUnit(second))
    case ConfigRule.AT_LEAST:
      return t('{0} 不能小于 {1}。', item, inUnit(first))
    case ConfigRule.ABSOLUTE_PATH:
      return t('{0} 必须是绝对路径或以 ~ 开头。', item)
    default:
      return undefined
  }
}

/** 操作的名称，与系统菜单里的一致。 */
export function issueActionName(action: IssueAction): string | undefined {
  switch (action) {
    case IssueAction.GRANT_SCREEN_RECORDING:
      return t('打开屏幕录制设置…')
    case IssueAction.RELAUNCH:
      return t('重新启动 Amai')
    case IssueAction.OPEN_STATUS:
      return t('查看运行状态…')
    case IssueAction.OPEN_MODEL_SETTINGS:
      return t('打开模型设置…')
    case IssueAction.OPEN_DEVICES:
      return t('打开设备设置…')
    case IssueAction.REVEAL_CONFIG:
      return t('显示配置文件')
    case IssueAction.OPEN_DOWNLOADS:
      return t('打开下载页面…')
    case IssueAction.OPEN_ASSISTANT_SETTINGS:
      return t('打开设置…')
    default:
      return undefined
  }
}
