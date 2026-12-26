/** 长期记忆的分区。契约里用这些名称，界面显示的名称在这里给出。 */
import { t } from './i18n'

/** 六个主题分区，顺序与 macOS 版一致。授权按它们分开给，活动也按它们标注涉及的类别。 */
export const MEMORY_TOPICS = ['general', 'work', 'goals', 'social', 'health', 'finance'] as const

export type MemoryTopic = (typeof MEMORY_TOPICS)[number]

/** 不认识的名称（以后追加的分区）照原样显示。 */
export function categoryName(category: string): string {
  switch (category) {
    case 'general':
      return t('综合')
    case 'work':
      return t('工作')
    case 'goals':
      return t('目标')
    case 'social':
      return t('社交')
    case 'health':
      return t('健康')
    case 'finance':
      return t('财务')
    case 'daily':
      return t('每日记录')
    default:
      return category
  }
}
