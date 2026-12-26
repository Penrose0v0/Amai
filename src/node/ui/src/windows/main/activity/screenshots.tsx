/** 一条活动那段时间里的画面：列表里的一张缩略图，详情里的若干张。 */
import { timestampFromDate } from '@bufbuild/protobuf/wkt'
import { keepPreviousData, useQuery } from '@tanstack/react-query'
import { useCallback, useState } from 'react'
import { ObservationImage, Screenshot } from '@/components/observation-image'
import { InlineError } from '@/components/states'
import { Spinner } from '@/components/ui/feedback'
import { ObservationService, type ObservationFrame } from '@/gen/amai/v1/observation_pb'
import type { ActivityRecord } from '@/gen/amai/v1/records_pb'
import { formatTimeSeconds, toDate } from '@/lib/format'
import { t } from '@/lib/i18n'
import { IMAGE_HEIGHT } from '@/lib/images'
import { rpcQuery } from '@/lib/rpc'
import { cn } from '@/lib/utils'
import { timesOf } from './records'

/** 详情里最多显示几张。 */
const LIMIT = 12

/** 均匀抽取的几张，只取这条活动自己的窗口：同时进行的另一件事不会混进来。 */
function framesOf(activity: ActivityRecord, limit: number) {
  const { start, end } = timesOf(activity)
  return rpcQuery(ObservationService.method.listFrames, { activityId: activity.id, fromTime: timestampFromDate(start), toTime: timestampFromDate(end), limit })
}

/** 列表右侧的缩略图：这段时间中间的一张。没有画面时留空，位置不变，各行的文字才同宽。 */
export function ActivityThumbnail({ activity, className }: { activity: ActivityRecord; className?: string }) {
  const [ref, isSeen] = useSeen()
  const frames = useQuery({ ...framesOf(activity, 1), enabled: isSeen, placeholderData: keepPreviousData })
  const [isLoaded, setLoaded] = useState(false)
  const frame = frames.data?.frames[0]
  const isWaiting = frames.isPending || (frame && !isLoaded)
  return (
    <span
      ref={ref}
      aria-hidden
      className={cn(
        'h-20 w-32 shrink-0 overflow-hidden rounded-[7px]',
        isWaiting && 'bg-muted has-[[data-missing]]:bg-transparent',
        isLoaded && 'ring-1 ring-border',
        className,
      )}
    >
      {frame ? (
        <ObservationImage
          id={frame.id}
          maxHeight={IMAGE_HEIGHT.strip}
          alt=""
          className="size-full object-cover"
          fallback={() => <span data-missing />}
          onLoad={() => setLoaded(true)}
        />
      ) : null}
    </span>
  )
}

/** 滚到看得见之后才为 true：一天有几十条活动，看不见的不必逐条去查画面。 */
function useSeen(): [(element: HTMLElement | null) => (() => void) | undefined, boolean] {
  const [isSeen, setSeen] = useState(false)
  const ref = useCallback((element: HTMLElement | null) => {
    if (!element) return undefined
    const observer = new IntersectionObserver(
      (entries) => {
        if (!entries.some((entry) => entry.isIntersecting)) return
        observer.disconnect()
        setSeen(true)
      },
      { scrollMargin: '300px' },
    )
    observer.observe(element)
    return () => observer.disconnect()
  }, [])
  return [ref, isSeen]
}

/** 详情里的截图。读不出图的（已过期、文件损坏）不留空位；一张都没有时说明一句。 */
export function ActivityScreenshots({ activity }: { activity: ActivityRecord }) {
  // 正在进行的活动会不断延长：换一批之前先留着原来的。
  const frames = useQuery({ ...framesOf(activity, LIMIT), placeholderData: keepPreviousData })
  if (frames.isPending) {
    return (
      <p role="status" className="flex items-center gap-1.5 text-callout text-muted-foreground">
        <Spinner className="icon-12" />
        {t('正在读取…')}
      </p>
    )
  }
  if (!frames.data) return <InlineError error={frames.error} onRetry={() => void frames.refetch()} />
  return (
    <div className="group">
      <p className="text-callout text-muted-foreground group-has-[img]:hidden">{t('这段时间没有保存截图。')}</p>
      <div className="grid grid-cols-[repeat(auto-fill,minmax(140px,1fr))] gap-x-2 gap-y-2.5">
        {frames.data.frames.map((frame) => (
          <figure key={frame.id} className="min-w-0 not-has-[img]:hidden">
            <Screenshot id={frame.id} maxHeight={IMAGE_HEIGHT.preview} enlargedHeight={IMAGE_HEIGHT.full} alt={captionOf(frame)} />
            <figcaption className="mt-[3px] truncate text-caption text-muted-foreground tabular-nums">{captionOf(frame)}</figcaption>
          </figure>
        ))}
      </div>
    </div>
  )
}

function captionOf({ time, appName }: ObservationFrame): string {
  const at = toDate(time)
  return [at && formatTimeSeconds(at), appName].filter(Boolean).join(' · ')
}
