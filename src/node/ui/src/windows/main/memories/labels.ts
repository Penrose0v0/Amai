/** 记忆的来历、状态、所在位置与写入失败的说法。「记忆」页与人物共用。 */
import { Code, ConnectError } from '@connectrpc/connect'
import { Banknote, Briefcase, CircleUser, Folder, Heart, Target, Users, type LucideIcon } from 'lucide-react'
import { PrivacyLevel } from '@/gen/amai/v1/common_pb'
import { MemoryStatus, type MemoryRecord } from '@/gen/amai/v1/records_pb'
import { errorText } from '@/lib/errors'
import { t } from '@/lib/i18n'
import { categoryName } from '@/lib/memory-categories'
import { privacyLevelName } from '@/lib/privacy'
import { sectionName } from './organizer'

export function categoryIcon(category: string): LucideIcon {
  switch (category) {
    case 'general':
      return CircleUser
    case 'work':
      return Briefcase
    case 'goals':
      return Target
    case 'social':
      return Users
    case 'health':
      return Heart
    case 'finance':
      return Banknote
    default:
      return Folder
  }
}

/** 写明是"记忆"而不只是一个数：只写"N 条"在英文里没有通用的量词。 */
export function memoryCount(count: number): string {
  return count === 1 ? t('1 条记忆') : t('{0} 条记忆', count)
}

/** "工作 · Lumen"。 */
export function memoryLocation(memory: Pick<MemoryRecord, 'category' | 'section'>): string {
  return [categoryName(memory.category), sectionName(memory)].filter(Boolean).join(' · ')
}

export function memoryStatusName(status: MemoryStatus): string {
  switch (status) {
    case MemoryStatus.RETIRED:
      return t('已撤下')
    case MemoryStatus.MERGED:
      return t('已合并')
    default:
      return t('有效')
  }
}

/** 列表里只标出不对外开放的等级：健康与财务里几乎每条都是 L2，每行标一遍只是噪音。完整的等级在详情里。 */
export function levelNote(level: PrivacyLevel): string | undefined {
  return level >= PrivacyLevel.L3 ? privacyLevelName(level) : undefined
}

/** 一条记忆、一次修改是谁写下的（契约里的 `origin` 与 `changed_by`）。认不出的照原样显示。 */
export function originName(origin: string): string {
  if (origin === 'user') return t('你写的')
  if (origin === 'import') return t('从 Markdown 记忆导入')
  if (origin.startsWith('agent:')) return t('Amai 整理生成')
  if (origin.startsWith('legacy:')) return t('旧版时间线导入')
  if (origin.startsWith('rule:') || origin.startsWith('fallback:')) return t('按规则生成')
  return origin
}

/** 这条记忆为什么受用户的保护；不受保护时为空。 */
export function protectionReasons(memory: Pick<MemoryRecord, 'origin' | 'userEditedAt' | 'confirmTime'>): string[] {
  return [memory.origin === 'user' ? t('你写的') : '', memory.userEditedAt ? t('你改过') : '', memory.confirmTime ? t('你确认过') : ''].filter(Boolean)
}

/**
 * 读写记忆失败的说明。Hub 用同一个错误码表示几种不合规的写入，只能从固定的说法里认出来
 * （src/hub/internal/store/memory.go）；认不出的给一句笼统的话，不显示原文。
 */
export function memoryErrorText(error: unknown): string {
  const { code, rawMessage } = ConnectError.from(error)
  switch (code) {
    case Code.InvalidArgument:
      if (rawMessage.includes('already has exactly this text')) return t('同一分类里已经有一条文字完全相同的记忆。')
      if (rawMessage.includes('text is empty')) return t('文字不能为空。')
      if (rawMessage.includes('was merged into')) return t('这条记忆已经被合并进另一条，请修改保留下来的那条。')
      return t('这次修改没有被接受。')
    case Code.NotFound:
      return t('这一条已经不存在，可能刚被删除。')
    case Code.PermissionDenied:
      return t('没有读取这些数据的授权。')
    case Code.Unavailable:
      if (rawMessage === 'store unavailable') return t('Amai 的数据文件无法打开。原文件已原样保留，没有被删除或重建。')
      return errorText(error)
    default:
      return errorText(error)
  }
}
