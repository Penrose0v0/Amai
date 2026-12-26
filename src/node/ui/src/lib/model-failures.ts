/** 模型调用与检测失败的原因给用户看的说明。类别见契约的 `ModelCallFailure.kind`，助手的状态与回答的失败用同一套。 */
import { Code, ConnectError } from '@connectrpc/connect'
import { errorText, isHubUnreachable } from './errors'
import { t } from './i18n'

export interface ModelFailure {
  kind: string
  /** 服务端的说明、找不到的路径；没有时为空。 */
  detail?: string
  /** HTTP 状态码；不是 HTTP 错误、或不知道时为 0。 */
  statusCode?: number
}

/** `service` 是缺少密钥或模型时要说出的服务（Anthropic、OpenAI）。 */
export function modelFailureText(failure: ModelFailure, service: string): string {
  return knownFailure(failure, service) ?? t('本地错误：{0}', failure.detail || failure.kind)
}

/** ChatGPT 的登录与模型列表失败时，Hub 把原因写在错误说明里：`<类别>: <补充说明>`。没有写明类别的按一般的错误说明。 */
export function modelErrorText(error: unknown, service: string): string {
  const { code, rawMessage } = ConnectError.from(error)
  if (isHubUnreachable(error) || code === Code.DeadlineExceeded) return errorText(error)
  const [, kind, detail] = /^([a-z_]+)(?:: (.*))?$/s.exec(rawMessage) ?? []
  return (kind && knownFailure({ kind, detail }, service)) || errorText(error)
}

function knownFailure({ kind, detail = '', statusCode = 0 }: ModelFailure, service: string): string | undefined {
  // 没有补充说明时，不在句末留下一个冒号。
  const explained = (text: string) => (detail === '' ? text.replace(/\s*[:：]\s*$/, '') : text)
  const optional = (text: string) => (detail === '' ? text : t('{0}：{1}', text, detail))
  switch (kind) {
    case 'missing_api_key':
      return t('未设置 {0} API Key', service)
    case 'missing_model':
      return t('未设置 {0} 模型', service)
    case 'unauthorized':
      return explained(t('API Key 无效或无权限：{0}', detail))
    case 'bad_request':
      return explained(t('请求被拒绝：{0}', detail))
    case 'rate_limited':
      return t('请求过于频繁（429），稍后重试')
    case 'server':
      return t('服务端错误（{0}），稍后重试', statusCode === 0 ? '5xx' : String(statusCode))
    case 'network':
    case 'stream_interrupted':
      return explained(t('网络错误：{0}', detail))
    case 'refusal':
      return optional(t('模型拒绝回答'))
    case 'truncated':
      return t('输出被截断（达到 max_tokens）')
    case 'invalid_response':
      return t('无法解析服务端响应')
    case 'usage_limit':
      return optional(t('订阅额度已用尽'))
    case 'plan_not_eligible':
      return optional(t('当前订阅套餐不能用于此功能'))
    case 'sign_in_required':
      return explained(t('需要登录：{0}', detail))
    case 'tool_not_found':
      return detail === '' ? t('未在常见位置找到 claude，请在设置中指定路径') : t('找不到程序：{0}', detail)
    default:
      return undefined
  }
}
