/** 从各个窗口打开设置。设置是另一个窗口，由 Node 打开并告诉它停在哪一页。 */
import { NodeService, SettingsPage } from '@/gen/amai/node/v1/node_pb'
import { useCommandKey } from './list-navigation'
import { platform } from './platform'
import { call } from './rpc'

/** 不指明哪一页时停在上次的那一页。 */
export async function openSettings(page = SettingsPage.UNSPECIFIED): Promise<void> {
  await call(NodeService.method.openSettings, { page })
}

/** 用 Ctrl+, 打开设置。macOS 上的 ⌘, 属于系统菜单里的「设置…」，页面不能先把它截走。 */
export function useSettingsShortcut(): void {
  // 只经过本机的 Node。它没有应答时整个应用都不能用，不为一个快捷键另外说明。
  const open = () => void openSettings().catch(() => undefined)
  useCommandKey(',', platform() === 'windows' ? open : undefined)
}
