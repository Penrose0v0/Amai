import { Network } from 'lucide-react'
import { t } from '@/lib/i18n'
import { useNodeStatus } from '@/lib/node-status'
import { QuietNotice } from './states'

/** 设置里保存在 Hub 上的几页（模型、助手、隐私），连着另一台设备时在最上面说明一次：改的是那台设备上的，页面里的"本机"也指它。 */
export function RemoteHubNotice() {
  const hub = useNodeStatus()?.hub
  if (!hub?.remote) return null
  return <QuietNotice icon={Network}>{t('这些设置保存在「{0}」上，对连接它的所有设备生效。这一页里的「本机」「这台 Mac」指的是「{1}」。', hub.name, hub.name)}</QuietNotice>
}
