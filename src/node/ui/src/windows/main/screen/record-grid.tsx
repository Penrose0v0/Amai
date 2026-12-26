/** 没有关键词时：按时间分组的缩略图。 */
import { memo, useCallback } from 'react'
import { AppIcon } from '@/components/app-icon'
import type { ObservationHit } from '@/gen/amai/v1/observation_pb'
import { formatMonthDay, formatTime, formatWeekday, isSameDay, relativeDayName, toDate } from '@/lib/format'
import { t, useLocale } from '@/lib/i18n'
import { cn } from '@/lib/utils'
import { groupHits, placeGrid, TILE, tilePreviewHeight } from './record-layout'
import { RecordPreview, WindowTitle } from './record-preview'
import { RecordScroll } from './record-scroll'
import { appName } from './record-text'
import type { Records } from './use-records'

export function RecordGrid({ records }: { records: Records }) {
  const { hits, criteria } = records
  const byHour = isSameDay(criteria.from, criteria.to)
  const place = useCallback((width: number) => placeGrid(groupHits(hits, byHour), width), [hits, byHour])
  return (
    <RecordScroll records={records} place={place}>
      {(items) =>
        items.map((item) =>
          item.kind === 'heading' ? (
            <h2 key={item.key} className="absolute inset-x-0 truncate px-1 text-title3 font-semibold" style={{ top: item.top, height: item.height }}>
              {byHour ? formatTime(item.start) : dayTitle(item.start)}
            </h2>
          ) : (
            <RecordTile
              key={item.key}
              hit={item.hit}
              left={item.left}
              top={item.top}
              width={item.width}
              height={item.height}
              selected={item.key === records.selection}
              onToggle={records.toggle}
            />
          ),
        )
      }
    </RecordScroll>
  )
}

/** "今天 · 12月4日"、"12月2日 星期三"。 */
function dayTitle(day: Date): string {
  const relative = relativeDayName(day)
  return relative ? `${relative} · ${formatMonthDay(day)}` : `${formatMonthDay(day)} ${formatWeekday(day)}`
}

interface TileProps {
  hit: ObservationHit
  left: number
  top: number
  width: number
  height: number
  selected: boolean
  onToggle: (id: string) => void
}

/** 一张缩略图是一张小卡片：画面，下面是应用、时刻与窗口标题。滚动时一屏有几十张，只重画变了的。 */
const RecordTile = memo(function RecordTile({ hit, left, top, width, height, selected, onToggle }: TileProps) {
  useLocale()
  const at = toDate(hit.lastSeen)
  return (
    <button
      type="button"
      data-record={hit.id}
      aria-pressed={selected}
      className={cn('absolute flex flex-col rounded-card bg-card text-left ring-inset', selected ? 'ring-2 ring-primary' : 'ring-1 ring-card-border hover:ring-input')}
      style={{ left, top, width, height, padding: TILE.padding }}
      onClick={() => onToggle(hit.id)}
    >
      <RecordPreview hit={hit} height={tilePreviewHeight(width)}>
        {hit.count > 1 ? (
          <span
            className="absolute right-1.5 bottom-1.5 rounded-full bg-popover/85 px-1.5 py-px text-caption font-medium tabular-nums backdrop-blur-sm"
            title={t('同样的内容在这段时间里出现的次数')}
          >
            {t('{0} 次', hit.count)}
          </span>
        ) : null}
      </RecordPreview>
      <span className="flex flex-col gap-0.5 px-1 text-caption" style={{ marginTop: TILE.previewGap }}>
        <span className="flex items-center gap-[5px]">
          <AppIcon appId={hit.bundleId} size={14} />
          <span className="truncate font-medium">{appName(hit)}</span>
          <span className="ml-auto shrink-0 text-muted-foreground tabular-nums">{at ? formatTime(at) : null}</span>
        </span>
        <WindowTitle className="text-muted-foreground" title={hit.windowTitle ?? ''} />
      </span>
    </button>
  )
})
