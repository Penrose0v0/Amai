/** 按关键词检索全部日期的活动，新的在前。点一条回到它所在的那一天并选中它。 */
import { useInfiniteQuery } from '@tanstack/react-query'
import { Search } from 'lucide-react'
import { Card } from '@/components/card'
import { MinorHeading, PageScroll } from '@/components/layout'
import { SelectableRow } from '@/components/list'
import { EmptyState, ErrorState, InlineError, LoadingState } from '@/components/states'
import { Button } from '@/components/ui/button'
import { Spinner } from '@/components/ui/feedback'
import { ActivityService } from '@/gen/amai/v1/activity_pb'
import { MatchMode, type ActivityRecord } from '@/gen/amai/v1/records_pb'
import { errorText } from '@/lib/errors'
import { formatMonthDay } from '@/lib/format'
import { t } from '@/lib/i18n'
import { rpcPagedQuery } from '@/lib/rpc'
import { useMainWindow } from '../frame'
import { timeRangeText, timesOf, titleOf } from './records'

const PAGE_SIZE = 50

export function SearchResults({ keywords }: { keywords: string }) {
  const search = useInfiniteQuery(
    rpcPagedQuery(
      ActivityService.method.searchActivities,
      (pageToken) => ({ keywords, match: MatchMode.ALL, pageSize: PAGE_SIZE, pageToken }),
      (page) => page.nextPageToken,
    ),
  )
  const found = search.data?.pages.flatMap((page) => page.activities)
  if (!found) {
    return (
      <PageScroll>
        {search.error ? <ErrorState title={t('无法检索活动')} error={search.error} onRetry={() => void search.refetch()} /> : <LoadingState />}
      </PageScroll>
    )
  }
  if (found.length === 0) {
    return (
      <PageScroll>
        <EmptyState icon={Search} title={t('没有「{0}」的结果', keywords)} description={t('检查拼写或尝试新的搜索。')} />
      </PageScroll>
    )
  }
  const loadMore = () => void search.fetchNextPage()
  return (
    <PageScroll contentClassName="flex flex-col gap-2.5">
      {search.isRefetchError ? <InlineError error={search.error} onRetry={() => void search.refetch()} /> : null}
      {/* 后面还有没读出来的：不能把已经读出的条数说成一共找到的。 */}
      <MinorHeading className="px-1">{found.length === 1 ? t('找到 1 条活动') : t('找到 {0} 条活动', search.hasNextPage ? `${found.length}+` : found.length)}</MinorHeading>
      <Card>
        <ol>
          {found.map((activity) => (
            <li key={activity.id}>
              <ResultRow activity={activity} />
            </li>
          ))}
        </ol>
      </Card>
      {search.isFetchNextPageError ? (
        <InlineError error={t('后面的结果没有读出来：{0}', errorText(search.error))} onRetry={loadMore} className="px-1" />
      ) : search.hasNextPage ? (
        <Button className="self-center" disabled={search.isFetchingNextPage} onClick={loadMore}>
          {search.isFetchingNextPage ? <Spinner className="icon-13" /> : null}
          {t('加载更多')}
        </Button>
      ) : found.length > PAGE_SIZE ? (
        <p className="text-center text-callout text-muted-foreground">{t('已显示全部 {0} 条结果', found.length)}</p>
      ) : null}
    </PageScroll>
  )
}

function ResultRow({ activity }: { activity: ActivityRecord }) {
  const { open } = useMainWindow()
  const { id, day, summary } = activity
  return (
    // 点一条是去那一天，不是选中：不带"按下"的状态。
    <SelectableRow compact selected={false} aria-pressed={undefined} className="flex flex-col gap-1 py-[9px]" onClick={() => open('activity', { day, activityId: id })}>
      <span className="text-caption text-muted-foreground tabular-nums">{`${formatMonthDay(timesOf(activity).start)} · ${timeRangeText(activity)}`}</span>
      <span className="line-clamp-2 text-headline wrap-anywhere">{titleOf(activity)}</span>
      {summary ? <span className="line-clamp-2 text-callout wrap-anywhere text-muted-foreground">{summary}</span> : null}
    </SelectableRow>
  )
}
