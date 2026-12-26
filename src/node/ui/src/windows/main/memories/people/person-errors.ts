/** 读写人物失败的说明。 */
import { Code, ConnectError } from '@connectrpc/connect'
import { t } from '@/lib/i18n'
import { memoryErrorText } from '../labels'

/**
 * Hub 用同一个错误码表示几种不合规的写入，只能从固定的说法里认出来（src/hub/internal/store/person.go）；
 * 认不出的给一句笼统的话，不显示原文。
 */
export function personErrorText(error: unknown): string {
  const { code, rawMessage } = ConnectError.from(error)
  if (code !== Code.InvalidArgument && code !== Code.FailedPrecondition) return memoryErrorText(error)
  const says = (reason: string) => rawMessage.includes(reason)
  if (says('person name is empty')) return t('名称不能为空。')
  if (says('person name is too long') || says('an alias is too long')) return t('名称或别名太长了，请控制在 120 个字以内。')
  if (says('too many aliases')) return t('别名太多了，最多 20 个。')
  if (says('a person attribute is too long')) return t('有一项信息太长了，请控制在 400 个字以内。')
  if (says('too many person attributes')) return t('信息的项数太多了，最多 20 项。')
  if (says('was merged into')) return t('这份档案已经并入另一份，请修改保留下来的那份。')
  return t('这次修改没有被接受。')
}
