/** 一天的活动，按时间从早到晚。离开与暂停的时段是很轻的一行，说明时间线上的那段空白是什么。 */
import { Calendar, CircleAlert, CirclePause, Clock, Layers2, Lock, MoonStar, Sun, type LucideIcon } from 'lucide-react'
import { useId, type ReactNode } from 'react'
import { AppList } from '@/components/app-icon'
import { Card } from '@/components/card'
import { SelectableRow } from '@/components/list'
import { EmptyState, LoadingState, QuietNotice } from '@/components/states'
import { Button } from '@/components/ui/button'
import type { ActivityRecord } from '@/gen/amai/v1/records_pb'
import { formatDuration, formatTime } from '@/lib/format'
import { t } from '@/lib/i18n'
import { cn } from '@/lib/utils'
import { remoteHubText } from '@/windows/settings/shared/issue-text'
import { useMainWindow } from '../frame'
import { activityItem, screenRange, type DayContent, type DayItem, type DayReading } from './day'
import type { DayStatus } from './day-status'
import { durationText, isPlaceholder, isUserProtected, timeRangeText, timesOf, titleOf } from './records'
import { ActivityThumbnail } from './screenshots'
import type { DayStatistics } from './statistics'

interface TimelineProps {
  content: DayContent
  status: DayReading['status']
  isToday: boolean
  selected: DayItem | undefined
  /** 点一次打开详情，再点一次关闭。 */
  onToggle: (item: DayItem) => void
}

export function Timeline({ content: { day, activities, statistics }, status, isToday, selected, onToggle }: TimelineProps) {
  if (activities.length === 0) return status === 'unknown' ? <LoadingState /> : <DayEmpty day={day} status={status} isToday={isToday} />
  const byId = new Map(activities.map((activity) => [activity.id, activity]))
  return (
    <>
      <Card>
        <DayTotal statistics={statistics} />
        <ol aria-label={t('活动')}>
          {activities.map((activity) => {
            const item = activityItem(activity.id)
            const row = { activity, selected: item === selected, onClick: () => onToggle(item) }
            const others = statistics.concurrent.get(activity.id) ?? []
            return (
              <li key={activity.id}>
                {isPlaceholder(activity) ? <PlaceholderRow {...row} /> : <ActivityRow {...row} concurrent={others.flatMap((id) => byId.get(id) ?? [])} />}
              </li>
            )
          })}
        </ol>
      </Card>
      {status && status !== 'unknown' ? <QuietNotice icon={STATUS_ICON[status.kind]}>{statusNote(status)}</QuietNotice> : null}
    </>
  )
}

/** 这一天的活动一共多久。同时进行的时间只算一次，会比各条相加的少，有这种情况时说明。 */
function DayTotal({ statistics: { total, parallel } }: { statistics: DayStatistics }) {
  if (total === 0) return null
  const overlaps = parallel >= 60_000
  return (
    <p
      className="px-2.5 pt-1.5 pb-1 text-caption text-muted-foreground"
      title={overlaps ? t('同时进行的几件事只算一次时间，所以合计会少于各条活动的时长之和。') : undefined}
    >
      {overlaps ? t('活动合计 {0}，其中 {1}同时进行多件事', formatDuration(total), formatDuration(parallel)) : t('活动合计 {0}', formatDuration(total))}
    </p>
  )
}

interface RowProps {
  activity: ActivityRecord
  selected: boolean
  onClick: () => void
}

/** 时间一栏同宽，各行的标题才能对齐。 */
const TIME_COLUMN = 'w-[62px] shrink-0 text-right whitespace-nowrap tabular-nums'

function ActivityRow({ activity, concurrent, selected, onClick }: RowProps & { concurrent: readonly ActivityRecord[] }) {
  const details = useId()
  const { start, end } = timesOf(activity)
  return (
    <SelectableRow
      compact
      selected={selected}
      data-item={activityItem(activity.id)}
      aria-label={rowLabel(activity)}
      aria-describedby={details}
      className="flex items-start gap-4 py-2.5"
      onClick={onClick}
    >
      <span className={cn(TIME_COLUMN, 'pt-px')}>
        <span className="block text-callout font-medium">{formatTime(start)}</span>
        {end > start ? <span className="mt-0.5 block text-caption text-faint-foreground">{formatTime(end)}</span> : null}
      </span>
      <span className="flex min-w-0 flex-1 flex-col gap-[5px]">
        <span className="line-clamp-2 text-headline wrap-anywhere">{titleOf(activity)}</span>
        <span id={details} className="flex flex-col gap-1.5">
          {activity.summary ? <span className="line-clamp-3 text-callout leading-[1.45] wrap-anywhere text-muted-foreground">{activity.summary}</span> : null}
          <span className="flex flex-wrap items-center gap-x-2 gap-y-0.5 text-caption text-faint-foreground">
            <AppList appIds={activity.apps} className="max-w-full" />
            <span>{durationText(activity)}</span>
            <ConcurrentMark others={concurrent} />
            {isUserProtected(activity) ? (
              <span title={t('受你的保护')}>
                <Lock role="img" aria-label={t('受你的保护')} className="icon-10" strokeWidth={2.75} />
              </span>
            ) : null}
          </span>
        </span>
      </span>
      <ActivityThumbnail activity={activity} className="hidden @min-[624px]:block" />
    </SelectableRow>
  )
}

function PlaceholderRow({ activity, selected, onClick }: RowProps) {
  return (
    <SelectableRow
      compact
      selected={selected}
      data-item={activityItem(activity.id)}
      aria-label={rowLabel(activity)}
      className="flex items-baseline gap-4 py-1.5 text-faint-foreground"
      onClick={onClick}
    >
      <span className={cn(TIME_COLUMN, 'text-caption')}>{formatTime(timesOf(activity).start)}</span>
      <span className="min-w-0 flex-1 truncate text-callout">{`${titleOf(activity)} · ${durationText(activity)}`}</span>
    </SelectableRow>
  )
}

const rowLabel = (activity: ActivityRecord) => `${titleOf(activity)}, ${timeRangeText(activity)}`

/** 进行的同时还有别的活动。它们的标题在悬停说明里，也在详情里列出。 */
function ConcurrentMark({ others }: { others: readonly ActivityRecord[] }) {
  if (others.length === 0) return null
  return (
    <span className="inline-flex items-center gap-[3px]" title={others.map(titleOf).join('\n')}>
      <Layers2 className="icon-10" aria-hidden />
      {others.length === 1 ? t('与另一件事同时进行') : t('与另外 {0} 件事同时进行', others.length)}
    </span>
  )
}

const STATUS_ICON: Record<DayStatus['kind'], LucideIcon> = { 'hub-outdated': CircleAlert, paused: CirclePause, pending: Clock, 'generation-off': MoonStar }

/** 已有活动时，时间线末尾的一句说明。 */
function statusNote(status: DayStatus): string {
  switch (status.kind) {
    case 'hub-outdated':
      return remoteHubText(status.hub)
    case 'paused':
      return t('记录已暂停。继续记录后，新的活动会出现在这里。')
    case 'pending':
      return status.since ? t('{0} 之后的屏幕记录还没有整理成活动，Amai 每隔一段时间整理一次。', formatTime(status.since)) : t('这一天的屏幕记录还没有整理成活动。')
    case 'generation-off':
      return t('之后的屏幕记录没有整理成活动：记忆生成没有开启。')
  }
}

/** 这一天没有活动。原因不同，说法也不同；有屏幕记录时给出去看它的入口。 */
function DayEmpty({ day, status, isToday }: { day: string; status: DayStatus | undefined; isToday: boolean }) {
  const { open } = useMainWindow()
  const { icon, title, description } = emptyWording(status, isToday)
  return (
    <EmptyState icon={icon} title={title} description={description} className="py-14">
      {status?.kind === 'pending' || status?.kind === 'generation-off' ? <Button onClick={() => open('screen', screenRange(day))}>{t('查看屏幕记录')}</Button> : null}
    </EmptyState>
  )
}

function emptyWording(status: DayStatus | undefined, isToday: boolean): { icon: LucideIcon; title: string; description: ReactNode } {
  switch (status?.kind) {
    case 'hub-outdated':
      return { icon: STATUS_ICON['hub-outdated'], title: t('今天还没有活动'), description: remoteHubText(status.hub) }
    case 'paused':
      return { icon: STATUS_ICON.paused, title: t('记录已暂停'), description: t('今天还没有活动。在菜单栏的 Amai 菜单里继续记录后，新的活动会出现在这里。') }
    case 'pending':
      return { icon: STATUS_ICON.pending, title: t('还没有整理完'), description: t('这一天的屏幕记录还没有整理成活动。Amai 每隔一段时间整理一次，稍后再来看。') }
    case 'generation-off':
      return {
        icon: STATUS_ICON['generation-off'],
        title: t('屏幕记录没有整理成活动'),
        description: t('这一天有屏幕记录，但记忆生成没有开启。在设置里开启后，Amai 会把屏幕记录整理成活动与记忆。'),
      }
    case undefined:
      return isToday
        ? { icon: Sun, title: t('今天还没有活动'), description: t('Amai 会把屏幕记录整理成活动，按时间显示在这里。') }
        : { icon: Calendar, title: t('这一天没有活动'), description: t('这一天没有屏幕记录，或者记录已经超过保留期限。') }
  }
}
