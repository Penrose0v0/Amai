/** 助手可以读取的内容：每个范围一个等级上限。保存在 Hub 的授权表里（主体 `assistant`），由 Hub 在读取时执行。 */
import { PrivacyLevel } from '@/gen/amai/v1/common_pb'
import type { AccessGrant } from '@/gen/amai/v1/privacy_pb'
import { formatList } from '@/lib/format'
import { t } from '@/lib/i18n'
import { MEMORY_TOPICS, categoryName, type MemoryTopic } from '@/lib/memory-categories'
import { privacyLevelName } from '@/lib/privacy'

type AssistantScope = `memory:${MemoryTopic}` | 'activity' | 'observation'

export const ASSISTANT_SCOPES: readonly AssistantScope[] = [...MEMORY_TOPICS.map((topic) => `memory:${topic}` as const), 'activity', 'observation']

/** 没有授权：完全读不到。 */
export const NO_ACCESS = PrivacyLevel.UNSPECIFIED

/** 每个范围都有一项。 */
export type AssistantAccess = Readonly<Record<AssistantScope, PrivacyLevel>>

function accessBy(level: (scope: AssistantScope) => PrivacyLevel): AssistantAccess {
  return Object.fromEntries(ASSISTANT_SCOPES.map((scope) => [scope, level(scope)])) as AssistantAccess
}

export function assistantAccess(grants: readonly AccessGrant[]): AssistantAccess {
  return accessBy((scope) => grants.find((grant) => grant.principal === 'assistant' && grant.scope === scope)?.maxLevel ?? NO_ACCESS)
}

/** 两份授权都允许的部分。 */
export function commonAccess(a: AssistantAccess, b: AssistantAccess): AssistantAccess {
  return accessBy((scope) => Math.min(a[scope], b[scope]))
}

/** 有没有哪个范围是新开放的，或上限变高了。 */
export function widens(next: AssistantAccess, current: AssistantAccess): boolean {
  return ASSISTANT_SCOPES.some((scope) => next[scope] > current[scope])
}

/** 新开放到 L2 的范围：这一级的内容泄露后可能造成严重伤害，要单独说明。 */
export function newlySensitive(next: AssistantAccess, current: AssistantAccess): readonly AssistantScope[] {
  return ASSISTANT_SCOPES.filter((scope) => next[scope] === PrivacyLevel.L2 && current[scope] !== PrivacyLevel.L2)
}

export function scopeName(scope: AssistantScope): string {
  switch (scope) {
    case 'activity':
      return t('活动记录（时间线与每日总结）')
    case 'observation':
      return t('屏幕历史（屏幕上出现过的文字）')
    default:
      return categoryName(scope.slice('memory:'.length))
  }
}

/** 开放了的范围与上限，写成一句：「工作（L1 中）和财务（L2 高）」。 */
export function describeAccess(access: AssistantAccess): string {
  const granted = ASSISTANT_SCOPES.filter((scope) => access[scope] !== NO_ACCESS)
  return granted.length === 0 ? t('（无）') : formatList(granted.map((scope) => t('{0}（{1}）', scopeName(scope), privacyLevelName(access[scope]))))
}
