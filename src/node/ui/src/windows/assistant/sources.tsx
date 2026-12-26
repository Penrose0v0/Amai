import { CalendarDays, FileText } from 'lucide-react'
import { useState } from 'react'
import { Button } from '@/components/ui/button'
import type { AssistantMemorySource } from '@/gen/amai/v1/assistant_pb'
import { t } from '@/lib/i18n'
import { categoryName } from '@/lib/memory-categories'
import { openSource } from './panel'

/** 面板很小，来源多的时候先列这么多。 */
const SHOWN = 8

/** 回答用到的记忆：每日记录打开那一天的活动，其余打开所在的分区。 */
export function Sources({ sources }: { sources: readonly AssistantMemorySource[] }) {
  const [expanded, setExpanded] = useState(false)
  if (sources.length === 0) return null
  const shown = expanded ? sources : sources.slice(0, SHOWN)
  return (
    <div role="group" aria-label={t('记忆来源')} className="flex flex-col items-start gap-1.5">
      <p className="text-caption text-faint-foreground">{t('记忆来源')}</p>
      <ul className="flex max-w-full flex-wrap gap-1.5">
        {shown.map((source, index) => (
          <li key={index} className="max-w-full">
            <button
              type="button"
              title={source.file}
              className="flex h-[22px] max-w-full items-center gap-1 rounded-full bg-secondary px-2 text-sub text-muted-foreground hover:bg-secondary-hover hover:text-foreground"
              onClick={() => openSource(source)}
            >
              {source.category === 'daily' ? <CalendarDays className="icon-12" aria-hidden /> : <FileText className="icon-12" aria-hidden />}
              <span className="truncate">{sourceName(source)}</span>
            </button>
          </li>
        ))}
        {shown.length < sources.length ? (
          <li>
            <Button variant="link" className="h-[22px] text-sub" onClick={() => setExpanded(true)}>
              {t('显示全部 {0} 条', sources.length)}
            </Button>
          </li>
        ) : null}
      </ul>
    </div>
  )
}

function sourceName({ category, section, date }: AssistantMemorySource): string {
  const parts = category === 'daily' ? [date || t('每日记录'), section] : [categoryName(category), section, date]
  return parts.filter(Boolean).join(' · ')
}
