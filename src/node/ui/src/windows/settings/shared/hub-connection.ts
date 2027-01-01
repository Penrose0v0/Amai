import { HubPhase, type HubConnection } from '@/gen/amai/node/v1/node_pb'
import { t } from '@/lib/i18n'

/** 与 Hub 的连接此刻怎么样，几个字。原因与怎么办由问题列表说明。 */
export function hubPhaseName({ phase, needsUpdate }: HubConnection): string {
  switch (phase) {
    case HubPhase.CONNECTED:
      return needsUpdate ? t('已连接（需要更新）') : t('已连接')
    case HubPhase.ADOPTING:
      return t('正在接管现有的数据…')
    case HubPhase.UPGRADING_DATABASE:
      return t('正在升级数据库…')
    case HubPhase.RESTARTING:
      return t('正在重新启动…')
    case HubPhase.FAILED:
      return t('没有运行')
    case HubPhase.UNREACHABLE:
      return t('连不上')
    case HubPhase.NEEDS_PAIRING:
    case HubPhase.IDENTITY_CHANGED:
      return t('需要重新配对')
    case HubPhase.INCOMPATIBLE:
      return t('版本不兼容')
    default:
      return t('正在连接…')
  }
}
