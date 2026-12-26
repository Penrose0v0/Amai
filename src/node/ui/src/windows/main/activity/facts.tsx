/** 详情最下面"关于这条记录"的几行：隐私等级、涉及的类别。 */
import { ChevronsUpDown } from 'lucide-react'
import { FactRow } from '@/components/list'
import { PrivacyBadge, PrivacyBasis, PrivacyLevelMenu } from '@/components/privacy'
import { Button } from '@/components/ui/button'
import { Tooltip } from '@/components/ui/feedback'
import { Menu, MenuCheckboxItem, MenuContent, MenuItem, MenuSeparator, MenuTrigger } from '@/components/ui/menu'
import type { PrivacyLevel } from '@/gen/amai/v1/common_pb'
import type { ContentTopics } from '@/gen/amai/v1/records_pb'
import { formatList } from '@/lib/format'
import { t } from '@/lib/i18n'
import { categoryName, MEMORY_TOPICS, type MemoryTopic } from '@/lib/memory-categories'
import { privacyLevelAudience } from '@/lib/privacy'

interface PrivacyRowProps {
  level: PrivacyLevel
  basis: string
  disabled?: boolean
  /** 不给时只显示，不能改。 */
  onSelect?: (level: PrivacyLevel) => void
}

/** 等级、它的由来，以及这个等级会开放给谁。 */
export function PrivacyRow({ level, basis, disabled = false, onSelect }: PrivacyRowProps) {
  return (
    <FactRow label={t('隐私等级')}>
      <span className="flex flex-wrap items-center gap-x-2 gap-y-1">
        {onSelect ? (
          <PrivacyLevelMenu
            level={level}
            disabled={disabled}
            hint={t('你可以调高或调低。你设定的等级不会再随来源变化；L4 表示绝不发给云端模型，只有你能设定。')}
            onSelect={onSelect}
          />
        ) : (
          <PrivacyBadge level={level} />
        )}
        <PrivacyBasis basis={basis} level={level} />
      </span>
      <Explanation>{privacyLevelAudience(level)}</Explanation>
    </FactRow>
  )
}

interface TopicsRowProps {
  /** 还没有判断时为 undefined。 */
  topics: ContentTopics | undefined
  disabled: boolean
  /** 空列表是"不涉及个人信息"，`null` 撤掉用户的设定、恢复自动判断。 */
  onSelect: (categories: MemoryTopic[] | null) => void
}

/** 活动涉及哪几个类别：外部 Agent 与助手要读到它，每个类别都得对它们开放。 */
export function TopicsRow({ topics, disabled, onSelect }: TopicsRowProps) {
  const chosen = topics?.categories ?? []
  const hint = t('外部 Agent 和助手要读到这条活动，这里的每个类别都得对它开放。你设定之后，它不再自动变化。')
  return (
    <FactRow label={t('涉及类别')}>
      <Menu>
        <Tooltip content={hint}>
          <MenuTrigger asChild disabled={disabled}>
            <Button className="h-auto min-h-6 max-w-full py-0.5 text-left whitespace-normal" aria-label={`${t('涉及类别')}: ${topicsText(topics)}`}>
              {topicsText(topics)}
              <ChevronsUpDown className="icon-12 text-muted-foreground" aria-hidden />
            </Button>
          </MenuTrigger>
        </Tooltip>
        <MenuContent>
          {MEMORY_TOPICS.map((topic) => (
            <MenuCheckboxItem key={topic} checked={chosen.includes(topic)} onCheckedChange={(included) => onSelect(withTopic(chosen, topic, included))}>
              {categoryName(topic)}
            </MenuCheckboxItem>
          ))}
          <MenuSeparator />
          <MenuItem onSelect={() => onSelect([])}>{t('不涉及个人信息')}</MenuItem>
          <MenuItem disabled={!topics?.byUser} onSelect={() => onSelect(null)}>
            {t('恢复自动判断')}
          </MenuItem>
        </MenuContent>
      </Menu>
      <Explanation>
        {!topics ? t('只有开放了全部类别的 Agent 能读到。其他 Agent 第一次读到之前，由记忆模型判断。') : topics.byUser ? t('由你设定') : t('由模型判断')}
      </Explanation>
    </FactRow>
  )
}

/** 勾上或去掉一个类别。总是按固定的先后排列，勾选的次序不影响显示。 */
export function withTopic(chosen: readonly string[], topic: MemoryTopic, included: boolean): MemoryTopic[] {
  return MEMORY_TOPICS.filter((candidate) => (candidate === topic ? included : chosen.includes(candidate)))
}

function topicsText(topics: ContentTopics | undefined): string {
  if (!topics) return t('尚未判断')
  return topics.categories.length === 0 ? t('不涉及个人信息') : formatList(topics.categories.map(categoryName))
}

function Explanation({ children }: { children: string }) {
  return <p className="mt-1 text-caption text-muted-foreground">{children}</p>
}
