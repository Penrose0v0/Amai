/** 隐私等级的标签、菜单与说明：活动、记忆、人物、屏幕记录与设置页共用。 */
import type { PrivacyLevel } from '@/gen/amai/v1/common_pb'
import { PrivacyLevel as Level } from '@/gen/amai/v1/common_pb'
import { t, useLocale } from '@/lib/i18n'
import { ASSIGNABLE_LEVELS, classifyingModel, privacyBasisName, privacyLevelAudience, privacyLevelName } from '@/lib/privacy'
import { MEMORY_TOPICS, categoryName } from '@/lib/memory-categories'
import { cn } from '@/lib/utils'
import topicExamples from '@/locales/privacy-topics.json'
import { Tooltip } from './ui/feedback'
import { Menu, MenuContent, MenuRadioGroup, MenuRadioItem, MenuTrigger } from './ui/menu'

const COLORS: Partial<Record<PrivacyLevel, string>> = {
  [Level.L0]: 'text-success',
  [Level.L1]: 'text-info',
  [Level.L2]: 'text-warning',
  [Level.L3]: 'text-destructive',
  [Level.L4]: 'text-protected',
}

/** 等级标签：颜色加文字，不只靠颜色区分。未分类是中性的灰色，不做成警示。 */
export function PrivacyBadge({ level, className }: { level: PrivacyLevel; className?: string }) {
  return (
    <span
      className={cn(
        'relative inline-block shrink-0 overflow-hidden rounded-full px-[7px] py-0.5 text-caption font-medium whitespace-nowrap before:absolute before:inset-0 before:bg-current before:opacity-12',
        COLORS[level] ?? 'text-muted-foreground',
        className,
      )}
    >
      {privacyLevelName(level)}
    </span>
  )
}

/** 显示当前等级，选一个新的等级立即生效（由使用处写入）。 */
export function PrivacyLevelMenu({
  level,
  onSelect,
  disabled,
  hint,
  label,
}: {
  level: PrivacyLevel
  onSelect: (level: PrivacyLevel) => void
  disabled?: boolean
  /** 悬停时的说明；缺省是这个等级会开放给谁。 */
  hint?: string
  /** 给读屏软件的名称，例如这个等级属于哪一块内容。 */
  label?: string
}) {
  return (
    <Menu>
      <Tooltip content={hint ?? privacyLevelAudience(level)}>
        <MenuTrigger disabled={disabled} aria-label={`${label ?? t('隐私等级')}: ${privacyLevelName(level)}`} className="rounded-full hover:brightness-95 disabled:opacity-50">
          <PrivacyBadge level={level} />
        </MenuTrigger>
      </Tooltip>
      <PrivacyLevelMenuContent level={level} onSelect={onSelect} />
    </Menu>
  )
}

/** 选等级的菜单内容；触发的按钮由使用处给出（"整条设为"）。 */
export function PrivacyLevelMenuContent({ level, onSelect }: { level?: PrivacyLevel; onSelect: (level: PrivacyLevel) => void }) {
  return (
    <MenuContent align="end">
      <MenuRadioGroup value={level === undefined ? '' : String(level)} onValueChange={(value) => onSelect(Number(value))}>
        {ASSIGNABLE_LEVELS.map((candidate) => (
          <MenuRadioItem key={candidate} value={String(candidate)}>
            {privacyLevelName(candidate)}
          </MenuRadioItem>
        ))}
      </MenuRadioGroup>
    </MenuContent>
  )
}

/** 等级的由来（用户设定、由模型分类……），模型的名称放在悬停提示里。没有可说的由来时什么都不显示。 */
export function PrivacyBasis({ basis, level }: { basis: string; level: PrivacyLevel }) {
  const name = privacyBasisName(basis, level)
  if (!name) return null
  return (
    <span className="text-caption text-muted-foreground" title={classifyingModel(basis)}>
      {name}
    </span>
  )
}

/** 各个等级与"未分类"各自意味着什么。放在弹出层里。 */
export function PrivacyLegend() {
  return (
    <div className="flex flex-col gap-2.5">
      <h2 className="text-headline">{t('隐私等级')}</h2>
      {[...ASSIGNABLE_LEVELS, Level.UNSPECIFIED].map((level) => (
        <div key={level}>
          <PrivacyBadge level={level} />
          <p className="mt-0.5 text-callout text-muted-foreground">{privacyLevelAudience(level)}</p>
        </div>
      ))}
      <hr className="border-border" />
      <p className="text-callout">{t('Amai 自己的记忆生成（本机模型，或你选定的云端模型）会处理除 L4 以外的全部内容，包括未分类的内容。')}</p>
      <p className="text-callout">{t('等级只决定内容最多可以开放给谁；助手和外部 Agent 只读得到你授权的范围里、不超过上限的内容。')}</p>
    </div>
  )
}

interface TopicExamplesProps {
  /** 只显示这些主题；缺省是全部六个。 */
  topics?: readonly (typeof MEMORY_TOPICS)[number][]
  /** 高于这个等级的例子标上"读不到"；`null` 不标。 */
  readableUpTo?: PrivacyLevel | null
}

/** 六个记忆主题各自的 L0–L3 例子，与分类用的提示词同一份（locales/privacy-topics.json）。引导、助手设置与授权共用。 */
export function PrivacyTopicExamples({ topics = MEMORY_TOPICS, readableUpTo = Level.L2 }: TopicExamplesProps) {
  const locale = useLocale()
  return (
    <div className="flex flex-col gap-3">
      <p className="text-callout text-muted-foreground">
        {t('等级按内容泄露后可能造成的伤害及其可能性来定。同一个主题里，透露到什么程度决定等级，主题本身不决定等级；信息是否公开也不改变等级。')}
      </p>
      {topics.map((topic) => (
        <section key={topic} className="flex flex-col gap-1">
          <h3 className="text-callout font-semibold">{categoryName(topic)}</h3>
          {/* 等级一列按最宽的标签对齐：英文、日文的标签比中文长。 */}
          <dl className="grid grid-cols-[auto_1fr] items-baseline gap-x-2 gap-y-1">
            {topicExamples[topic].map((example, index) => {
              const level: PrivacyLevel = index + 1
              return (
                <div key={level} className="contents">
                  <dt>
                    <PrivacyBadge level={level} />
                  </dt>
                  <dd className="text-callout">
                    {example[locale]}
                    {readableUpTo !== null && level > readableUpTo ? <span className="block text-caption text-muted-foreground">{t('助手和外部 Agent 读不到')}</span> : null}
                  </dd>
                </div>
              )
            })}
          </dl>
        </section>
      ))}
    </div>
  )
}
