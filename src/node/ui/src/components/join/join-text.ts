import { JoinError } from '@/gen/amai/node/v1/devices_pb'
import { t } from '@/lib/i18n'

/** 没有连接上的原因，以及怎么办。没有出错时为 undefined。 */
export function joinErrorText(error: JoinError, attemptsLeft = 0): string | undefined {
  switch (error) {
    case JoinError.UNSPECIFIED:
      return undefined
    case JoinError.INVALID_ADDRESS:
      return t('地址的格式不对。可以输入 IP 地址或主机名，例如 192.168.1.5。')
    case JoinError.UNREACHABLE:
      return t('连不上这个地址。请确认两台 Mac 在同一个网络、那台 Mac 上的 Amai 正在运行，并且在设置的「设备」里打开了「允许其他设备连接」。如果系统问过是否允许 Amai 查找本地网络上的设备，需要选择允许。')
    case JoinError.NOT_VERIFIED:
      return t('无法确认对方就是你要连接的 Mac，没有完成配对。请检查地址后重新开始。')
    case JoinError.TOO_MANY_REQUESTS:
      return t('那台 Mac 暂时不接受新的请求（刚拒绝过，或请求太多）。几分钟后再试。')
    case JoinError.HUB_TOO_OLD:
      return t('那台 Mac 上的 Amai 版本太旧，请先更新。')
    case JoinError.DENIED:
      return t('对方没有允许这台 Mac 连接。')
    case JoinError.EXPIRED:
      return t('请求已过期，请重新开始。')
    case JoinError.WRONG_CODE:
      return t('验证码不对，还可以再试 {0} 次。', attemptsLeft)
    case JoinError.TOO_MANY_WRONG_CODES:
      return t('验证码输错的次数太多，请重新开始。')
    case JoinError.SECRET_STORE:
      return t('没能把这台 Mac 的密钥保存到钥匙串，没有完成配对。')
    default:
      return t('配对没有完成，请重新开始。')
  }
}
