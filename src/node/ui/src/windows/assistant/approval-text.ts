/** 等用户决定的操作怎么说：谁、在哪台机器上、要做什么，以及它的全部内容。用户只看得到这里写的，写不全的就不能让他批准。 */
import type { AgentApproval, PendingApproval } from '@/gen/amai/node/v1/assistant_pb'
import { type DeviceApproval, DeviceCapability, type DeviceLease, type DeviceOperation, type InputAction, PointerButton } from '@/gen/amai/v1/device_control_pb'
import { t } from '@/lib/i18n'
import { showingHiddenCharacters } from './hidden-characters'

/** 比"允许一次"更长的那个选项。 */
export interface LongerChoice {
  title: string
  /** 它包括什么。 */
  meaning: string
}

export interface ApprovalText {
  title: string
  /** 操作的全部内容，一字不改，只把看不见的字符写出来。 */
  detail: string
  note?: string | undefined
  longer?: LongerChoice | undefined
  /** 没法如实显示的只能拒绝。 */
  canAllow: boolean
}

/** Amai Agent 在 Hub 上的主体。 */
const AMAI_AGENT = 'external:mcp:amai-agent'

export function describeApproval({ source, unknownContent }: PendingApproval): ApprovalText {
  switch (source.case) {
    case 'agent':
      return describeAgent(source.value, unknownContent)
    case 'device':
      return describeDevice(source.value, unknownContent)
    default:
      return { title: t('有一项这个版本的 Amai 不认识的操作在等待批准'), detail: cannotBeShown(), canAllow: false }
  }
}

const cannotBeShown = () => t('无法显示它的内容，只能拒绝。更新 Amai 之后可以批准。')

// MARK: Agent 在它那台机器上要做的

function describeAgent(approval: AgentApproval, unknown: boolean): ApprovalText {
  // Agent 已经把看不见的字符写出来了；这里再过一遍不会改变什么，漏掉的也看得见。
  const { title, detail, grant, otherQuestion } = approval
  return {
    title: agentTitle(approval),
    detail: showingHiddenCharacters([title, detail, unknown ? cannotBeShown() : ''].filter(Boolean).join('\n')),
    note: otherQuestion ? t('来自另一段对话：{0}', showingHiddenCharacters(otherQuestion)) : undefined,
    longer: grant && !unknown ? { title: t('本次对话都允许'), meaning: describeGrant(showingHiddenCharacters(grant)) } : undefined,
    canAllow: !unknown,
  }
}

function agentTitle({ kind, machine: name }: AgentApproval): string {
  const machine = showingHiddenCharacters(name)
  switch (kind) {
    case 'execute':
      return t('Agent 想在「{0}」上运行命令', machine)
    case 'edit':
      return t('Agent 想在「{0}」上修改文件', machine)
    case 'delete':
      return t('Agent 想在「{0}」上删除文件', machine)
    case 'move':
      return t('Agent 想在「{0}」上移动文件', machine)
    case 'read':
    case 'search':
      return t('Agent 想在「{0}」上读取它工作目录之外的内容', machine)
    case 'fetch':
      return t('Agent 想访问网络')
    default:
      return t('Agent 想在「{0}」上使用一个工具', machine)
  }
}

/** Agent 用固定的几种英文说法说明"本次对话"包括什么（amai-agent 的 docs/api.md）。不认识的照原样显示。 */
function describeGrant(grant: string): string {
  const after = (prefix: string) => (grant.startsWith(prefix) ? grant.slice(prefix.length) : undefined)
  const folder = after('editing files in ')
  if (folder !== undefined) return t('本次对话里不再询问：修改 {0} 中的文件', folder)
  // 在别的设备上的：`running exactly on "<设备>"…`。
  if (after('running exactly: ') !== undefined || after('running exactly on ') !== undefined) return t('本次对话里不再询问：运行一模一样的命令')
  const host = after('fetching from ')
  if (host !== undefined) return t('本次对话里不再询问：访问 {0}', host)
  const tool = after('using ')
  if (tool !== undefined) return t('本次对话里不再询问：使用 {0}', tool)
  return grant
}

// MARK: 经 Hub 对设备的操作

interface ActionText {
  title: string
  detail?: string
  note?: string
  /** "一段时间内允许"包括什么；没有时只能逐次批准。 */
  lasting?: string
}

function describeDevice(approval: DeviceApproval, unknown: boolean): ApprovalText {
  const who = principalName(approval.principal)
  const device = showingHiddenCharacters(approval.deviceName)
  const action = unknown ? undefined : describeAction(approval.operation, who, device)
  if (!action) return { title: t('{0} 想在「{1}」上做一件这个版本的 Amai 不认识的事', who, device), detail: cannotBeShown(), canAllow: false }
  const minutes = Math.max(1, Math.floor(approval.leaseSeconds / 60))
  return {
    title: action.title,
    detail: showingHiddenCharacters(action.detail ?? ''),
    note: action.note,
    longer:
      approval.leaseSeconds > 0 && action.lasting
        ? { title: t('允许 {0} 分钟', minutes), meaning: t('{0} 分钟内不再询问：在「{1}」上{2}', minutes, device, action.lasting) }
        : undefined,
    canAllow: true,
  }
}

/** 没法如实显示时没有结果。 */
function describeAction(operation: DeviceOperation | undefined, who: string, device: string): ActionText | undefined {
  const action = operation?.action
  switch (action?.case) {
    case 'readContext':
      return { title: t('{0} 想查看「{1}」当前的窗口和选中的文字', who, device), lasting: t('查看它的窗口与屏幕') }
    case 'readScreen':
      return { title: t('{0} 想查看「{1}」的屏幕', who, device), lasting: t('查看它的窗口与屏幕') }
    case 'open': {
      const { application, target } = action.value
      return {
        title: target.case === undefined ? t('{0} 想在「{1}」上打开应用', who, device) : t('{0} 想在「{1}」上打开文件或网址', who, device),
        detail: [target.value, application].filter(Boolean).join('\n'),
        lasting: t('打开应用、文件与网址'),
      }
    }
    case 'run': {
      const { command, workingDirectory } = action.value
      return {
        title: t('{0} 想在「{1}」上运行命令', who, device),
        detail: command,
        note: t('所在目录：{0}', workingDirectory ? showingHiddenCharacters(workingDirectory) : '~'),
      }
    }
    case 'input':
      return describeInput(action.value, who, device)
    default:
      return undefined
  }
}

function describeInput({ input }: InputAction, who: string, device: string): ActionText | undefined {
  const lasting = t('点击、滚动与键盘输入')
  switch (input.case) {
    case 'click': {
      const { x, y, button, count } = input.value
      const kind = clickKind(button, count)
      if (kind === undefined) return undefined
      return { title: t('{0} 想在「{1}」上点击', who, device), detail: t('{0}截图上的位置 ({1}, {2})', kind, String(x), String(y)), lasting }
    }
    case 'scroll': {
      const { deltaX, deltaY } = input.value
      const sideways = deltaX < 0 ? t('向左 {0} 行', -deltaX) : t('向右 {0} 行', deltaX)
      const vertical = deltaY < 0 ? t('向上 {0} 行', -deltaY) : t('向下 {0} 行', deltaY)
      const moves = [...(deltaY !== 0 || deltaX === 0 ? [vertical] : []), ...(deltaX === 0 ? [] : [sideways])]
      return { title: t('{0} 想在「{1}」上滚动', who, device), detail: moves.join('\n'), lasting }
    }
    case 'type':
      return { title: t('{0} 想在「{1}」上输入文字', who, device), detail: input.value.text, lasting }
    case 'key':
      return { title: t('{0} 想在「{1}」上按键', who, device), detail: input.value.keys, lasting }
    default:
      return undefined
  }
}

/** 契约以后加了别的按键时，不能当成左键说给用户听。 */
function clickKind(button: PointerButton, count: number): string | undefined {
  switch (button) {
    case PointerButton.UNSPECIFIED:
    case PointerButton.LEFT:
      return count > 2 ? t('连续点击 {0} 次', count) : count === 2 ? t('双击') : t('点击')
    case PointerButton.RIGHT:
      return t('右键点击')
    default:
      return undefined
  }
}

function principalName(principal: string): string {
  if (principal === AMAI_AGENT) return 'Amai Agent'
  return showingHiddenCharacters(principal.split(':').findLast(Boolean) ?? principal)
}

// MARK: 一段时间内允许

/** 这个版本不认识的能力没有说法。 */
export function describeLease({ principal, deviceName, capability }: DeviceLease): string {
  const who = principalName(principal)
  const device = showingHiddenCharacters(deviceName)
  switch (capability) {
    case DeviceCapability.VIEW:
      return t('{0} 可以查看「{1}」的屏幕', who, device)
    case DeviceCapability.OPEN:
      return t('{0} 可以在「{1}」上打开应用与文件', who, device)
    case DeviceCapability.COMMAND:
      return t('{0} 可以在「{1}」上运行命令', who, device)
    case DeviceCapability.INPUT:
      return t('{0} 可以在「{1}」上点击与输入', who, device)
    default:
      return t('{0} 可以操作「{1}」', who, device)
  }
}
