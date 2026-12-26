/** 浏览一天：日期在顶部不随内容滚走，下面是这一天的总结、活动与笔记。 */
import { Info } from 'lucide-react'
import { useEffect, useLayoutEffect, useRef, useState } from 'react'
import { PageScroll } from '@/components/layout'
import { ErrorState, InlineError, LoadingState, QuietNotice } from '@/components/states'
import { t } from '@/lib/i18n'
import { moveSelection, useArrowKeys } from '@/lib/list-navigation'
import { cn } from '@/lib/utils'
import { itemsOf, type DayItem, type DayReading } from './day'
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
  const timeline = useRef<HTMLDivElement>(null)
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
    if (selected) rowOf(selected)?.scrollIntoView({ block: 'center' })
    // 今天从最近的一条看起。末尾为什么没有更新的内容，也要一眼看得到。
    else if (content.day === today && content.activities.length > 0) timeline.current?.scrollIntoView({ block: 'end' })
    else if (scroller.current) scroller.current.scrollTop = 0
  }, [content, selected, today])

  // 焦点跟着选择走：停在上一条的话，按空格打开的就不是正看着的这一条。关掉详情之后回到它原来的那一条上。
  const focused = useRef(selected)
  useEffect(() => {
    const target = selected ?? focused.current
    focused.current = selected
    if (!target || (document.activeElement !== document.body && !scroller.current?.contains(document.activeElement))) return
    rowOf(target)?.focus({ preventScroll: true })
  }, [selected])

  useArrowKeys((direction) => {
    if (!content || isLoading) return false
    const next = moveSelection(itemsOf(content), selected, direction === 'previous' || direction === 'up' ? -1 : 1)
    if (!next) return false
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
            {notice && !selected ? <QuietNotice icon={Info}>{notice}</QuietNotice> : null}
            <DayDigests notes={content.digests} {...list} />
            <div ref={timeline} className="flex scroll-mb-4 flex-col gap-3.5">
              <Timeline content={content} status={status} isToday={content.day === today} {...list} />
            </div>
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
function rowOf(item: DayItem): HTMLElement | undefined {
  return Array.from(document.querySelectorAll<HTMLElement>('[data-item]')).find((row) => row.dataset.item === item)
}
