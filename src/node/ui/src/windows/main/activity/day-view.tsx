/** 浏览一天：日期在顶部不随内容滚走，下面是这一天的总结、活动与笔记。 */
import { Info } from 'lucide-react'
import { useLayoutEffect, useRef, useState } from 'react'
import { PageScroll } from '@/components/layout'
import { ErrorState, InlineError, LoadingState, QuietNotice } from '@/components/states'
import { t } from '@/lib/i18n'
import { moveSelection, useArrowKeys } from '@/lib/list-navigation'
import { cn } from '@/lib/utils'
import { activityItem, itemsOf, type DayItem, type DayReading } from './day'
import { DayHeader } from './day-header'
import { DayDigests, DayNotes } from './day-notes'
import { Timeline } from './timeline'

interface DayViewProps {
  day: string
  today: string
  reading: DayReading
  selected: DayItem | undefined
  /** 上一次操作的结果需要说明的一句话。 */
  notice: string | undefined
  onGo: (day: string) => void
  onSelect: (item: DayItem | undefined) => void
  onNewNote: () => void
}

export function DayView({ day, today, reading, selected, notice, onGo, onSelect, onNewNote }: DayViewProps) {
  const { content, isLoading, status, error, retry } = reading
  const [isScrolled, setScrolled] = useState(false)
  const scroller = useRef<HTMLDivElement>(null)
  const settled = useRef<{ day?: string; item?: DayItem | undefined }>({})

  // 滚动只跟着两件事走：换了一天，与选中了另一条。内容重读、切走再切回来时不动，不抢用户的位置。
  useLayoutEffect(() => {
    if (!content) return
    const before = settled.current
    settled.current = { day: content.day, item: selected }
    if (content.day === before.day) {
      if (selected && selected !== before.item) rowOf(selected)?.scrollIntoView({ block: 'nearest' })
      return
    }
    const latest = content.day === today ? content.activities.at(-1) : undefined
    if (selected) rowOf(selected)?.scrollIntoView({ block: 'center' })
    else if (latest) rowOf(activityItem(latest.id))?.scrollIntoView({ block: 'end' })
    else scroller.current?.scrollTo({ top: 0 })
  }, [content, selected, today])

  useArrowKeys((direction) => {
    if (!content || isLoading) return false
    const next = moveSelection(itemsOf(content), selected, direction === 'previous' || direction === 'up' ? -1 : 1)
    if (!next) return false
    // 焦点在某一行上时跟着走：否则回车打开的仍是原来那一行。
    if (document.activeElement?.matches('[data-item]')) rowOf(next)?.focus({ preventScroll: true })
    onSelect(next)
    return true
  })

  const list = { selected, onToggle: (item: DayItem) => onSelect(item === selected ? undefined : item) }
  return (
    <>
      <DayHeader day={day} today={today} isLoading={isLoading} onGo={onGo} />
      {/* 内容滚到日期下面时才出现的一条细线。 */}
      <div aria-hidden className={cn('h-px shrink-0 bg-border', !isScrolled && 'opacity-0')} />
      <PageScroll ref={scroller} onScroll={(event) => setScrolled(event.currentTarget.scrollTop > 4)}>
        {content ? (
          // 新的一天还没有读出来：看到的仍是原来那天，不能再对它操作；很快读完时不闪一下。
          <div inert={isLoading} aria-busy={isLoading} className={cn('flex flex-col gap-3.5', isLoading && 'opacity-50 transition-opacity delay-200')}>
            {error ? <InlineError error={error} onRetry={retry} className="px-1" /> : null}
            {notice && !selected ? (
              <QuietNotice icon={Info} className="px-1">
                {notice}
              </QuietNotice>
            ) : null}
            <DayDigests notes={content.digests} {...list} />
            <Timeline content={content} status={status} isToday={content.day === today} {...list} />
            <DayNotes notes={content.notes} onNew={onNewNote} {...list} />
          </div>
        ) : error ? (
          <ErrorState title={t('无法读取活动')} error={error} onRetry={retry} />
        ) : (
          <LoadingState />
        )}
      </PageScroll>
    </>
  )
}

/** 一条在列表里的那一行。 */
export function rowOf(item: DayItem): HTMLElement | undefined {
  return Array.from(document.querySelectorAll<HTMLElement>('[data-item]')).find((row) => row.dataset.item === item)
}
