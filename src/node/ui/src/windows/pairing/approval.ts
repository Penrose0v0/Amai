/** 确认其他设备的配对请求：正在问哪一个、问到了哪一步（ADR-0027）。不含界面与通信。 */
import { PairingState, type PairingRequest } from '@/gen/amai/v1/pairing_pb'

/** 没有连接上的原因：验证码过期了、输错的次数用完了，或者还没来得及允许请求就失效了。 */
export type Failure = 'code-expired' | 'too-many-wrong-codes' | 'request-closed'

export type Approval = { request: PairingRequest } & (
  | { step: 'asking' }
  /** 已经允许，等新设备输入验证码。 */
  | { step: 'code'; code: string; validUntil: Date }
  | { step: 'finished' }
  | { step: 'failed'; failure: Failure }
)

/**
 * 读到最新的请求之后该显示什么。一次只问一个，问到有结果为止：用户正要点"允许"时，不能换成另一台设备。
 *
 * `requests` 按时间排列，`answered` 是用户已经处理过的。有几个时问最新的：更早的可能在上一个窗口里被用户关掉了，页面不知道。
 */
export function follow(current: Approval | undefined, requests: readonly PairingRequest[], answered: ReadonlySet<string>): Approval | undefined {
  const shown = current && progress(current, requests.find(({ requestId }) => requestId === current.request.requestId)?.state)
  if (shown) return shown
  const next = requests.findLast(({ requestId, state }) => state === PairingState.PENDING && !answered.has(requestId))
  return next && { step: 'asking', request: next }
}

/** `state` 为 undefined 是 Hub 已经忘掉这个请求：早就过期了。 */
function progress(current: Approval, state = PairingState.EXPIRED): Approval | undefined {
  switch (current.step) {
    case 'asking':
      // 对方取消重来、过期，或在另一台设备上回答过了：不用再问。
      return state === PairingState.PENDING ? current : undefined
    case 'code':
      switch (state) {
        case PairingState.PENDING:
        case PairingState.APPROVED:
          return current
        case PairingState.COMPLETED:
          return { step: 'finished', request: current.request }
        case PairingState.FAILED:
          return { step: 'failed', request: current.request, failure: 'too-many-wrong-codes' }
        default:
          return { step: 'failed', request: current.request, failure: 'code-expired' }
      }
    default:
      // 结果留到用户看过为止。
      return current
  }
}
