import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query'
import { useState } from 'react'
import { FormContent, FormSection } from '@/components/form'
import { Button } from '@/components/ui/button'
import { ConfirmDialog } from '@/components/ui/dialog'
import { Spinner } from '@/components/ui/feedback'
import { DeviceService, type RecoverSetAsideRecordsResponse, type SetAsideRecords } from '@/gen/amai/node/v1/devices_pb'
import { formatBytes, formatDateTimeRange, toDate } from '@/lib/format'
import { t } from '@/lib/i18n'
import { invalidate, rpcMutation, rpcQuery } from '@/lib/rpc'
import { OutcomeText, type Outcome } from '../model/form-parts'
import { LIVE_INTERVAL } from './live'

/** 换 Hub 或重新配对时还没有送到的记录。不自动上传：由用户决定恢复还是删除。 */
export function SetAsideSection() {
  const client = useQueryClient()
  const reread = () => invalidate(client, DeviceService.method.listSetAsideRecords)
  const recover = useMutation({ ...rpcMutation(DeviceService.method.recoverSetAsideRecords), onSettled: reread })
  const { data } = useQuery({
    ...rpcQuery(DeviceService.method.listSetAsideRecords, {}),
    staleTime: 0,
    // 恢复时条数一直在变：等它有了结果再读。
    refetchInterval: recover.isPending ? false : LIVE_INTERVAL,
  })
  const [discarding, setDiscarding] = useState<SetAsideRecords>()
  const items = data?.items ?? []
  if (items.length === 0 && recover.isIdle) return null
  return (
    <FormSection title={t('还没上传的记录')} footer={t('更换连接或重新配对之前留下的屏幕记录。选择恢复，会把它们上传到现在使用的 Amai；不处理就一直留在这台 Mac 上。')}>
      {items.map((item) => (
        <FormContent key={item.id} className="flex items-center gap-4">
          <div className="min-w-0 flex-1">
            <p>
              {t('{0} 条屏幕记录', item.count)} <span className="text-muted-foreground">· {formatBytes(item.bytes)}</span>
            </p>
            <Origin item={item} />
            {recover.isPending && recover.variables.id === item.id ? (
              <p role="status" className="mt-1 flex items-center gap-1.5 text-callout text-muted-foreground">
                <Spinner className="icon-12" />
                {t('正在恢复…')}
              </p>
            ) : null}
          </div>
          <div className="flex shrink-0 gap-2">
            <Button variant="destructive" disabled={recover.isPending} onClick={() => setDiscarding(item)}>
              {t('删除…')}
            </Button>
            <Button disabled={recover.isPending} onClick={() => recover.mutate({ id: item.id })}>
              {t('恢复')}
            </Button>
          </div>
        </FormContent>
      ))}
      {recover.isSuccess || recover.isError ? (
        <FormContent>
          <OutcomeText outcome={recoveryOutcome(recover.data)} />
        </FormContent>
      ) : null}
      {discarding ? <DiscardDialog item={discarding} onDiscarded={reread} onClose={() => setDiscarding(undefined)} /> : null}
    </FormSection>
  )
}

function Origin({ item: { oldestTime, newestTime, sameHub } }: { item: SetAsideRecords }) {
  const [start, end] = [toDate(oldestTime), toDate(newestTime)]
  return (
    <div className="mt-0.5 text-callout text-muted-foreground">
      {start && end ? <p>{formatDateTimeRange(start, end)}</p> : null}
      <p>{sameHub ? t('上一次配对时留下的') : t('原来要存到另一台 Mac')}</p>
    </div>
  )
}

/** 没有结果（调用本身失败了）与没有恢复完一样：剩下的都还在。 */
function recoveryOutcome(result: RecoverSetAsideRecordsResponse | undefined): Outcome {
  return result?.complete ? { text: t('已恢复 {0} 条，正在上传。', result.recovered) } : { text: t('没有全部恢复，剩下的还在，可以再试一次。'), failed: true }
}

function DiscardDialog({ item, onDiscarded, onClose }: { item: SetAsideRecords; onDiscarded: () => Promise<void>; onClose: () => void }) {
  const discard = useMutation({
    ...rpcMutation(DeviceService.method.discardSetAsideRecords),
    onSuccess: async () => {
      await onDiscarded()
      onClose()
    },
  })
  return (
    <ConfirmDialog
      open
      onOpenChange={onClose}
      title={t('删除还没上传的记录？')}
      description={t('这些屏幕记录只在这台 Mac 上，删除后无法恢复。')}
      confirmLabel={t('删除 {0} 条', item.count)}
      destructive
      pending={discard.isPending}
      error={discard.isError ? t('没有删除，请稍后再试。') : undefined}
      onConfirm={() => discard.mutate({ id: item.id })}
    />
  )
}
