/** 调用失败时给用户看的一句话。只按错误的类别给出，不显示 Hub 的原始说明（英文、面向开发者）。 */
import { Code, ConnectError } from '@connectrpc/connect'
import { t } from './i18n'

/** Node 没有得到 Hub 的结论（连不上、断开、超时）时固定用这句说明（docs/node-architecture.md §4）。 */
export const HUB_UNREACHABLE = 'hub unreachable'

/**
 * 连不上 Hub。与"Hub 说现在不行"的错误码相同（unavailable），只能由 Node 写的说明区分。
 * 具体原因（在启动、在重启、地址不对……）从 `useNodeStatus()` 的 `hub` 取。
 */
export function isHubUnreachable(error: unknown): boolean {
  return error instanceof ConnectError && error.code === Code.Unavailable && error.rawMessage === HUB_UNREACHABLE
}

/** 这台设备没有配对，或已经被 Hub 移除：要重新配对，重试没有用。 */
export function needsPairing(error: unknown): boolean {
  return error instanceof ConnectError && error.code === Code.Unauthenticated
}

export function isNotFound(error: unknown): boolean {
  return error instanceof ConnectError && error.code === Code.NotFound
}

export function isCancelled(error: unknown): boolean {
  if (error instanceof DOMException && error.name === 'AbortError') return true
  return error instanceof ConnectError && error.code === Code.Canceled
}

export function errorText(error: unknown): string {
  if (isHubUnreachable(error)) return t('暂时连不上 Amai Hub，连上之后会自动恢复。')
  switch (ConnectError.from(error).code) {
    case Code.Unavailable:
      return t('Amai Hub 现在处理不了，请稍后再试。')
    case Code.DeadlineExceeded:
      return t('等待超时，请再试一次。')
    case Code.NotFound:
      return t('内容已经不在了，可能刚被删除。')
    case Code.Aborted:
    case Code.FailedPrecondition:
      return t('内容在别处改过，请重新读取之后再试。')
    case Code.InvalidArgument:
      return t('填写的内容不符合要求。')
    case Code.ResourceExhausted:
      return t('请求太频繁，请稍后再试。')
    case Code.Unauthenticated:
      return t('这台设备与 Amai Hub 的配对已经失效，需要重新配对。')
    case Code.PermissionDenied:
      return t('Amai Hub 没有允许这次操作。')
    default:
      return t('出错了，请重试。')
  }
}
