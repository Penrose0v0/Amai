/** 从设置的一页跳到另一页：问题列表里的操作、"在「感知」里核对"这样的入口。由设置窗口提供。 */
import { createContext, useContext } from 'react'
import type { SettingsPage } from '@/gen/amai/node/v1/node_pb'

export const SettingsNavigation = createContext<(page: SettingsPage) => void>(() => undefined)

export function useShowSettingsPage(): (page: SettingsPage) => void {
  return useContext(SettingsNavigation)
}
