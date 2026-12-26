import { Code, ConnectError } from '@connectrpc/connect'
import { errorText, isHubUnreachable } from '@/lib/errors'
import { t } from '@/lib/i18n'

/** 一次提问为什么没有回答。写在问题下面，旁边就是"重试"，只说原因。模型具体出了什么问题在助手的状态里（availability.ts）。 */
export function failureText(error: unknown): string {
  if (isHubUnreachable(error)) return t('连不上 Amai Hub。')
  switch (ConnectError.from(error).code) {
    case Code.FailedPrecondition:
      return t('上一条消息还在生成中。')
    case Code.Unavailable:
      return t('助手现在不可用：Amai Hub 上的助手模型没有就绪。')
    // 配对失效、等得太久、问得太快：各有各的办法，一般的说明已经写清楚了。
    case Code.Unauthenticated:
    case Code.DeadlineExceeded:
    case Code.ResourceExhausted:
      return errorText(error)
    default:
      return t('出错了，请重试。')
  }
}
