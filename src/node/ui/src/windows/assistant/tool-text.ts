import type { ToolCall } from '@/gen/amai/node/v1/assistant_pb'
import { t } from '@/lib/i18n'

/** 一次工具调用给用户看的说法。两套记忆与设备操控的工具有自己的说法，其余用执行层给的标题。 */
export function describeTool({ name, title, input }: ToolCall): string {
  const device = input.device ?? ''
  const withInput = (text: string, key: string) => (input[key] ? t('{0}：{1}', text, input[key]) : text)
  switch (name) {
    case 'mcp__amai__search_memory':
      return withInput(t('检索个人记忆'), 'query')
    case 'mcp__amai__get_memory':
      return withInput(t('读取个人记忆'), 'category')
    case 'mcp__amai__get_timeline':
      return withInput(t('查看活动记录'), 'date')
    case 'mcp__amai__search_observations':
      return withInput(t('检索屏幕历史'), 'query')
    case 'mcp__amai__get_observation':
      return t('读取一条屏幕历史')
    case 'mcp__amai__get_evidence':
      return t('查看记忆的依据')
    case 'mcp__amai__list_devices':
      return t('查看可以操作的设备')
    case 'mcp__amai__get_current_context':
      return t('读取「{0}」当前的窗口', device)
    case 'mcp__amai__get_current_screen':
      return t('查看「{0}」的屏幕', device)
    case 'mcp__amai__open_on_device':
      return t('在「{0}」上打开 {1}', device, input.path || input.url || input.application || '')
    case 'mcp__amai__run_command':
      return t('在「{0}」上运行 {1}', device, input.command ?? '')
    case 'mcp__amai__control_screen':
      return t('在「{0}」上{1}', device, describeControl(input.action ?? ''))
    case 'mcp__amai-agent__memory_search':
      return withInput(t('检索 Agent 的记忆'), 'query')
    case 'mcp__amai-agent__memory_write':
      return withInput(t('记住'), 'text')
    case 'mcp__amai-agent__memory_update':
      return withInput(t('更新 Agent 的记忆'), 'text')
    case 'mcp__amai-agent__memory_delete':
      return t('删除一条 Agent 的记忆')
    case 'mcp__amai-agent__session_history':
      return t('查看以前的对话')
    default:
      return title || name
  }
}

function describeControl(action: string): string {
  switch (action) {
    case 'click':
      return t('点击')
    case 'double_click':
      return t('双击')
    case 'right_click':
      return t('右键点击')
    case 'scroll':
      return t('滚动')
    case 'type':
      return t('输入文字')
    case 'key':
      return t('按键')
    default:
      return action
  }
}
