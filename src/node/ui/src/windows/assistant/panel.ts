/** 面板此刻的样子：看着哪个窗口、固定没有、带不带屏幕。Node 在变化时给出完整的新状态。 */
import { useRef, useState } from 'react'
import { AssistantService, type PanelState } from '@/gen/amai/node/v1/assistant_pb'
import type { AssistantMemorySource } from '@/gen/amai/v1/assistant_pb'
import { call } from '@/lib/rpc'
import { useWatch } from '@/lib/streams'

/**
 * `onSummoned` 在每次唤出时调用一次，先于新的状态画出来：换成新的对话要赶在为它做准备之前。
 * `isFirst` 是这个页面第一次被唤出——页面可能刚被外壳重新加载，之前的对话要接回来。
 */
export function usePanel(onSummoned: (panel: PanelState, isFirst: boolean) => void) {
  const [panel, setPanel] = useState<PanelState>()
  const seen = useRef<bigint>(undefined)

  useWatch(AssistantService.method.watchPanel, {}, ({ state }) => {
    if (!state) return
    if (state.visible && state.shownCount !== seen.current) {
      const isFirst = seen.current === undefined
      seen.current = state.shownCount
      onSummoned(state, isFirst)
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

/** 收起面板。Esc、关闭按钮都走这里，固定的时候也一样：由 Node 记下面板关上了，再按快捷键就能唤出来。 */
export function closePanel(): void {
  quietly(() => call(AssistantService.method.closePanel, {}))
}

/** 在主窗口里打开回答引用的一条来源。 */
export function openSource(source: AssistantMemorySource): void {
  quietly(() => call(AssistantService.method.openSource, { source }))
}

export function openAssistantSettings(): void {
  quietly(() => call(AssistantService.method.openAssistantSettings, {}))
}

/** 这些操作只经过本机的 Node。它没有应答时整个应用都不能用，不在一个小按钮旁边另外说明。 */
function quietly(action: () => Promise<unknown>): void {
  action().catch(() => undefined)
}
