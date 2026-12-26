/** 筛选：时间范围与应用。关键词在窗口顶栏的搜索框里。 */
import { ChevronDown } from 'lucide-react'
import { useId, useMemo, useState } from 'react'
import { PageBar } from '@/components/layout'
import { TabStrip } from '@/components/tab-strip'
import { Button } from '@/components/ui/button'
import { Spinner, Tooltip } from '@/components/ui/feedback'
import { DateTimeInput } from '@/components/ui/input'
import { Menu, MenuContent, MenuRadioGroup, MenuRadioItem, MenuSeparator, MenuTrigger } from '@/components/ui/menu'
import type { ObservationHit } from '@/gen/amai/v1/observation_pb'
import { locale, t } from '@/lib/i18n'
import { RANGES, type Filter, type Range } from './criteria'

function rangeName(range: Range): string {
  switch (range) {
    case 'today':
      return t('今天')
    case 'yesterday':
      return t('昨天')
    case 'week':
      return t('最近 7 天')
    case 'custom':
      return t('自定义')
  }
}

interface FilterBarProps {
  filter: Filter
  onChange: (change: Partial<Filter>) => void
  hits: readonly ObservationHit[]
  searching: boolean
}

export function FilterBar({ filter, onChange, hits, searching }: FilterBarProps) {
  const id = useId()
  return (
    <>
      <PageBar>
        <TabStrip aria-label={t('时间范围')} items={RANGES.map((value) => ({ value, label: rangeName(value) }))} value={filter.range} onValueChange={(range) => onChange({ range })} />
        {/* 位置一直留着：转圈出现时，旁边的标签不能因为少了十几个像素就换一种排法。 */}
        <span role="status" className="size-3.5 shrink-0">
          {searching ? (
            <span className="block animate-appear [animation-delay:200ms] [animation-fill-mode:backwards]">
              <Spinner aria-label={t('正在读取…')} />
            </span>
          ) : null}
        </span>
        <AppFilter value={filter.app} onChange={(app) => onChange({ app })} hits={hits} />
      </PageBar>
      {filter.range === 'custom' ? (
        <PageBar className="pt-1.5">
          <div className="grid grid-cols-[auto_auto] items-center gap-x-2 gap-y-1.5 px-1 @min-[560px]:flex">
            <label htmlFor={`${id}-from`}>{t('从')}</label>
            <DateTimeInput id={`${id}-from`} value={filter.from} onChange={(from) => onChange({ from })} />
            <label htmlFor={`${id}-to`} className="@min-[560px]:ml-1">
              {t('到')}
            </label>
            <DateTimeInput id={`${id}-to`} value={filter.to} onChange={(to) => onChange({ to })} />
          </div>
        </PageBar>
      ) : null}
    </>
  )
}

/** 应用筛选：菜单里只有这次打开以来在结果中出现过的应用，不是全部应用的清单。 */
function AppFilter({ value, onChange, hits }: { value: string; onChange: (app: string) => void; hits: readonly ObservationHit[] }) {
  const names = useSeenApps(hits)
  return (
    <Menu>
      <Tooltip content={t('只看某一个应用的屏幕记录。菜单里是已显示的结果中出现过的应用。')}>
        <MenuTrigger asChild>
          <Button variant="ghost" size="medium" className="max-w-[200px] px-2">
            <span className="truncate">{value === '' ? t('全部应用') : value}</span>
            <ChevronDown className="icon-12 text-muted-foreground" aria-hidden />
          </Button>
        </MenuTrigger>
      </Tooltip>
      <MenuContent align="end">
        <MenuRadioGroup value={value} onValueChange={onChange}>
          <MenuRadioItem value="">{t('全部应用')}</MenuRadioItem>
          {names.length > 0 ? <MenuSeparator /> : null}
          {names.map((name) => (
            <MenuRadioItem key={name} value={name}>
              {name}
            </MenuRadioItem>
          ))}
        </MenuRadioGroup>
      </MenuContent>
    </Menu>
  )
}

function useSeenApps(hits: readonly ObservationHit[]): string[] {
  const [seen, setSeen] = useState<ReadonlySet<string>>(new Set())
  const current = useMemo(() => new Set(hits.flatMap((hit) => hit.appName || [])), [hits])
  const added = [...current].filter((name) => !seen.has(name))
  if (added.length > 0) setSeen(new Set([...seen, ...added]))
  return [...seen].sort(new Intl.Collator(locale(), { numeric: true }).compare)
}
