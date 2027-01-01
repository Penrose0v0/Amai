/** 面板此刻的样子：看着哪个窗口、固定没有、带不带屏幕。Node 在变化时给出完整的新状态。 */
import { useRef, useState } from 'react'
import { AssistantService, type PanelState } from '@/gen/amai/node/v1/assistant_pb'
import { SettingsPage } from '@/gen/amai/node/v1/node_pb'
import type { AssistantMemorySource } from '@/gen/amai/v1/assistant_pb'
import { platform } from '@/lib/platform'
import { call } from '@/lib/rpc'
import { openSettings } from '@/lib/settings-window'
import { useWatch } from '@/lib/streams'

/** `onSummoned` 在每次唤出时调用一次。 */
export function usePanel(onSummoned: () => void) {
  const [panel, setPanel] = useState<PanelState>()
  const summoned = useRef<bigint>(undefined)

  useWatch(AssistantService.method.watchPanel, {}, ({ state }) => {
    if (!state) return
    if (state.visible && state.shownCount !== summoned.current) {
      summoned.current = state.shownCount
      onSummoned()
    }
    setPanel(state)
  })

  const setOptions = (options: { pinned?: boolean; attachScreen?: boolean }) =>
    quietly(async () => {
      const { state } = await call(AssistantService.method.setPanelOptions, options)
      if (state) setPanel(state)
    })
  return { panel, setOptions }
}

/**
 * 放在哪个元素上，按住它自己露出来的地方就能拖动面板：macOS 上浮动的面板从空白处都拖得动，Windows 上只有标题栏（header.tsx）。
 * 不能放在会滚动的那一层：按住滚动条时动的会是窗口。
 */
export function dragsPanel() {
  return platform() === 'macos' ? { 'data-tauri-drag-region': true } : {}
}

/** 收起面板。Esc、关闭按钮都走这里，固定的时候也一样：由 Node 记下面板关上了，再按快捷键就能唤出来。 */
export function closePanel(): void {
  quietly(() => call(AssistantService.method.closePanel, {}))
}

/** 在主窗口里打开回答引用的一条来源。 */
export function openSource(source: AssistantMemorySource): void {
  quietly(() => call(AssistantService.method.openSource, { source }))
}

export function openAssistantSettings(): void {
  quietly(() => openSettings(SettingsPage.ASSISTANT))
}

/** 这些操作只经过本机的 Node。它没有应答时整个应用都不能用，不在一个小按钮旁边另外说明。 */
function quietly(action: () => Promise<unknown>): void {
  action().catch(() => undefined)
}
