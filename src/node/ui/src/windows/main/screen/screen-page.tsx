/**
 * 屏幕记录页：Amai 实际看到了什么——截图、应用、窗口标题与屏幕上的文字。
 *
 * 没有关键词时是按时间分组的缩略图，有关键词时是带命中处摘录的一列结果；点一条，右侧打开详情。
 * 读不出来与没有内容是两种不同的画面。
 */
import { useQueryClient } from '@tanstack/react-query'
import { AppWindow, CircleAlert, CircleEllipsis, RotateCw, Search } from 'lucide-react'
import { PageBar, PageScroll } from '@/components/layout'
import { EmptyState, ErrorState, LoadingState, QuietNotice } from '@/components/states'
import { ToolbarButton } from '@/components/toolbar'
import { Button } from '@/components/ui/button'
import { Menu, MenuContent, MenuItem, MenuTrigger } from '@/components/ui/menu'
import { ObservationService, type ObservationDetail, type ObservationHit } from '@/gen/amai/v1/observation_pb'
import { toDate } from '@/lib/format'
import { t } from '@/lib/i18n'
import { useOutdatedHub } from '@/lib/node-status'
import { rpcQuery } from '@/lib/rpc'
import { remoteHubText } from '@/windows/settings/shared/issue-text'
import { InspectorLayout, PageActions, useDestination, useMainWindow, usePage, type EraseRequest } from '../frame'
import { FilterBar } from './filter-bar'
import { RecordGrid } from './record-grid'
import { RecordInspector } from './record-inspector'
import { RecordList } from './record-list'
import { occurrenceSpan } from './record-text'
import { useRecords, type Records } from './use-records'

export default function ScreenPage() {
  const { beginErase } = useMainWindow()
  const client = useQueryClient()
  const records = useRecords(usePage())
  const outdatedHub = useOutdatedHub()
  useDestination('screen', records.arrive)

  const { selection } = records
  const closeInspector = () => records.select(undefined)
  const selectedHit = records.hits.find((hit) => hit.id === selection)
  const erase = () => {
    const detail = selection === undefined ? undefined : client.getQueryData(rpcQuery(ObservationService.method.getObservation, { id: selection }).queryKey)
    beginErase(detail?.observation ? eraseRecord(detail.observation, selectedHit) : eraseLastHour())
  }
  return (
    <InspectorLayout
      panel={selection === undefined ? null : <RecordInspector id={selection} hit={selectedHit} onClose={closeInspector} onErase={erase} />}
      onCollapse={closeInspector}
    >
      <PageActions>
        <ToolbarButton icon={RotateCw} label={t('刷新')} hint={t('重新读取这段时间的屏幕记录')} onClick={records.refresh} />
        <Menu>
          <MenuTrigger asChild>
            <ToolbarButton icon={CircleEllipsis} label={t('更多')} hint={t('更多操作')} menu />
          </MenuTrigger>
          <MenuContent align="end">
            <MenuItem onSelect={erase}>{t('删除时间段…')}</MenuItem>
          </MenuContent>
        </Menu>
      </PageActions>
      <FilterBar filter={records.filter} onChange={records.update} hits={records.hits} searching={records.searching} />
      {outdatedHub ? (
        <PageBar>
          <QuietNotice icon={CircleAlert}>{remoteHubText(outdatedHub)}</QuietNotice>
        </PageBar>
      ) : null}
      <Results records={records} />
    </InspectorLayout>
  )
}

function Results({ records }: { records: Records }) {
  const { hits, criteria } = records
  if (records.error) {
    return (
      <PageScroll>
        <ErrorState title={t('无法读取屏幕记录')} error={records.error} onRetry={records.refresh} />
      </PageScroll>
    )
  }
  if (records.pending) return <LoadingState />
  if (hits.length > 0) return criteria.keywords === '' ? <RecordGrid records={records} /> : <RecordList records={records} />
  if (criteria.keywords === '' && criteria.app === '') {
    return (
      <PageScroll>
        <EmptyState icon={AppWindow} title={t('这段时间没有屏幕记录')} description={t('Amai 记录屏幕之后，截图与屏幕上的文字会按时间显示在这里。')} />
      </PageScroll>
    )
  }
  return (
    <PageScroll>
      <EmptyState icon={Search} title={t('没有找到符合条件的屏幕记录')} description={t('可以换一个关键词或应用，或者扩大时间范围。')}>
        {records.filter.range === 'today' || records.filter.range === 'yesterday' ? (
          <Button onClick={() => records.update({ range: 'week' })}>{t('在最近 7 天里查找')}</Button>
        ) : null}
      </EmptyState>
    </PageScroll>
  )
}

const MINUTE = 60_000

/** 从正在看的一条打开：默认只删它被记录的那一刻。自定义范围从那一分钟开始，由用户自己放大，不替他多选。 */
function eraseRecord(detail: ObservationDetail, hit: ObservationHit | undefined): EraseRequest {
  const time = detail.wallTime
  const at = toDate(time)
  if (!time || !at) return eraseLastHour()
  const from = new Date(at)
  from.setSeconds(0, 0)
  const span = hit && occurrenceSpan(hit) && hit.firstSeen && hit.lastSeen ? { from: hit.firstSeen, to: hit.lastSeen, count: hit.count } : undefined
  return { from, to: new Date(from.getTime() + MINUTE), record: { time, ...(span ? { span } : {}) } }
}

function eraseLastHour(): EraseRequest {
  const now = new Date()
  return { from: new Date(now.getTime() - 60 * MINUTE), to: now }
}
