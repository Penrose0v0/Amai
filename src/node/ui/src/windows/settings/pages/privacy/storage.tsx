import type { UseQueryResult } from '@tanstack/react-query'
import { FormContent, FormRow, FormSection } from '@/components/form'
import { PrivacyBadge } from '@/components/privacy'
import { InlineError, LoadingState } from '@/components/states'
import { Button } from '@/components/ui/button'
import { PrivacyLevel } from '@/gen/amai/v1/common_pb'
import type { GetStatisticsResponse } from '@/gen/amai/v1/privacy_pb'
import { formatBytes, formatDateTime, formatDateTimeRange, formatNumber, toDate } from '@/lib/format'
import { t } from '@/lib/i18n'

/** 存了多少、各个等级各有多少。 */
export function StorageSection({ statistics: { data, error, isFetching, refetch } }: { statistics: UseQueryResult<GetStatisticsResponse> }) {
  return (
    <FormSection
      title={t('存储概况')}
      footer={<p>{t('未分类是内容刚保存时的正常状态：它不会开放给助手和外部 Agent（MCP 客户端等），Amai 自己的记忆生成会处理它，并在整理时标上等级。')}</p>}
    >
      {data ? <StatisticsRows statistics={data} /> : null}
      {error ? (
        <FormContent>
          <InlineError error={error} onRetry={() => void refetch()} />
        </FormContent>
      ) : data ? (
        <FormContent>
          <Button disabled={isFetching} onClick={() => void refetch()}>
            {t('刷新')}
          </Button>
        </FormContent>
      ) : (
        <LoadingState className="py-6" />
      )}
    </FormSection>
  )
}

function StatisticsRows({ statistics }: { statistics: GetStatisticsResponse }) {
  const count = (value: number) => t('{0} 个', formatNumber(value))
  return (
    <>
      <FormRow label={t('感知数据')}>{t('{0} 条', formatNumber(statistics.observations))}</FormRow>
      <FormRow label={t('内容块')}>{count(statistics.blocks)}</FormRow>
      {/* 下标 0 是 L0；契约里的 L0 是 1，0 留给"未分类"。 */}
      {statistics.blocksByLevel.map((blocks, index) => (
        <FormRow key={index} label={<PrivacyBadge level={index + 1} />}>
          {count(blocks)}
        </FormRow>
      ))}
      <FormRow label={<PrivacyBadge level={PrivacyLevel.UNSPECIFIED} />}>{count(statistics.unclassifiedBlocks)}</FormRow>
      {statistics.fileBytes > 0n ? <FormRow label={t('数据库大小')}>{formatBytes(statistics.fileBytes)}</FormRow> : null}
      {span(statistics)}
    </>
  )
}

function span({ earliest, latest }: GetStatisticsResponse) {
  const start = toDate(earliest)
  const end = toDate(latest)
  if (!start || !end) return null
  return <FormRow label={t('时间跨度')}>{start < end ? formatDateTimeRange(start, end) : formatDateTime(start)}</FormRow>
}
