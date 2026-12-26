/**
 * 删除一段时间的屏幕记录：选范围 → 看清会删什么 → 单独确认 → 删除 → 结果。
 *
 * 删除按时间段进行，这段时间里所有应用与窗口的内容都会删掉，所以把范围与条数写在最显眼的位置；由它们生成的活动、记忆与
 * 人物会一并删除，也逐条列出来。没有看到会删什么之前，不能进入确认。
 */
import { useMutation, useQuery } from '@tanstack/react-query'
import { useState, type ReactNode } from 'react'
import { InlineError } from '@/components/states'
import { Button } from '@/components/ui/button'
import { RadioGroup, RadioGroupItem } from '@/components/ui/choice'
import { ConfirmDialog, Dialog, DialogContent } from '@/components/ui/dialog'
import { Spinner } from '@/components/ui/feedback'
import { DateTimeInput } from '@/components/ui/input'
import { ObservationService, type EraseRangeResponse, type PreviewEraseResponse } from '@/gen/amai/v1/observation_pb'
import { errorText } from '@/lib/errors'
import { t } from '@/lib/i18n'
import { rpcMutation, rpcQuery } from '@/lib/rpc'
import type { EraseRequest } from '../frame'
import { eraseRange, eraseRangeText, type EraseScope } from './erase-range'

export default function EraseDialog({ request, onClose }: { request: EraseRequest; onClose: () => void }) {
  const [scope, setScope] = useState<EraseScope>(request.record ? 'moment' : 'custom')
  const [custom, setCustom] = useState({ from: request.from, to: request.to })
  const [confirming, setConfirming] = useState(false)
  const range = eraseRange(request, scope, custom)
  // 删除完成之后不用在这里刷新别的页面：删除会作为变更回来，正在显示的内容与图像都由它重读（lib/changes.ts）。
  const erase = useMutation(rpcMutation(ObservationService.method.eraseRange))
  const preview = useQuery({
    ...rpcQuery(ObservationService.method.previewErase, range ?? {}),
    enabled: range !== undefined && !erase.isPending && !erase.isSuccess,
    // 每次都重新统计：同一段时间里可能又有了新的内容。
    staleTime: 0,
    gcTime: 0,
  })

  if (erase.isSuccess) {
    return (
      <Dialog open onOpenChange={onClose}>
        <DialogContent
          title={t('删除屏幕记录')}
          className="w-[520px]"
          footer={
            <Button variant="primary" size="medium" autoFocus onClick={onClose}>
              {t('完成')}
            </Button>
          }
        >
          <p role="status">{resultText(erase.data)}</p>
        </DialogContent>
      </Dialog>
    )
  }

  const plan = range && preview.data && !preview.isError ? preview.data : undefined
  const count = plan && countText(eraseRangeText(request, scope, custom), scope, plan.counts?.observations ?? 0)
  return (
    <Dialog open onOpenChange={onClose}>
      <DialogContent
        title={t('删除屏幕记录')}
        className="w-[520px]"
        locked={erase.isPending}
        footer={
          <>
            {erase.isPending ? <Spinner className="mr-auto windows:mr-0 windows:ml-auto" aria-label={t('正在删除…')} /> : null}
            <Button size="medium" disabled={erase.isPending} onClick={onClose}>
              {t('取消')}
            </Button>
            <Button size="medium" variant="destructive" disabled={!plan || erase.isPending} onClick={() => setConfirming(true)}>
              {t('删除…')}
            </Button>
          </>
        }
      >
        <fieldset disabled={erase.isPending} className="flex flex-col gap-3.5">
          <RadioGroup aria-label={t('删除范围')} value={scope} onValueChange={(value) => setScope(value as EraseScope)} disabled={erase.isPending}>
            {request.record ? <ScopeOption value="moment">{t('只删除这一刻')}</ScopeOption> : null}
            {request.record?.span ? <ScopeOption value="span">{t('这段内容出现的整个时间段（共 {0} 次）', request.record.span.count)}</ScopeOption> : null}
            <ScopeOption value="custom">{t('自定义时间范围')}</ScopeOption>
          </RadioGroup>
          {scope === 'custom' ? (
            <div className="grid grid-cols-[auto_1fr] items-center gap-x-2.5 gap-y-1.5 pl-[23px]">
              <label htmlFor="erase-from">{t('开始')}</label>
              <DateTimeInput id="erase-from" className="justify-self-start" value={custom.from} onChange={(from) => setCustom({ ...custom, from })} />
              <label htmlFor="erase-to">{t('结束')}</label>
              <DateTimeInput id="erase-to" className="justify-self-start" value={custom.to} aria-invalid={!range} onChange={(to) => setCustom({ ...custom, to })} />
            </div>
          ) : null}
          <div aria-live="polite" className="flex flex-col gap-2 rounded-compact bg-muted p-3 text-callout">
            {!range ? (
              <p className="text-warning">{t('结束时间必须晚于开始时间')}</p>
            ) : preview.isError ? (
              <InlineError error={t('无法统计这段时间内的屏幕记录：{0}', errorText(preview.error))} onRetry={() => void preview.refetch()} />
            ) : plan ? (
              <Plan plan={plan}>{count}</Plan>
            ) : (
              <p className="flex items-center gap-2">
                <Spinner />
                {t('正在统计这段时间内的屏幕记录…')}
              </p>
            )}
            <p className="text-muted-foreground">
              {t('删除的是这段时间内所有应用和窗口的屏幕文字、窗口标题和应用记录，而不只是你选中的那一条。同样的文字如果在这段时间之外也出现过，那些记录会保留。')}
            </p>
            <p className="text-muted-foreground">{t('删除后无法恢复，这段时间之后也不会再被补录。')}</p>
          </div>
        </fieldset>
        {erase.isError ? <InlineError className="mt-3" error={t('没有删除：{0}', errorText(erase.error))} /> : null}
        <ConfirmDialog
          open={confirming}
          onOpenChange={setConfirming}
          title={t('永久删除这段时间的屏幕记录？')}
          description={`${count ?? ''}\n${t('删除后无法恢复。')}`}
          confirmLabel={t('永久删除')}
          destructive
          onConfirm={() => {
            setConfirming(false)
            if (range && plan) erase.mutate(range)
          }}
        />
      </DialogContent>
    </Dialog>
  )
}

function ScopeOption({ value, children }: { value: EraseScope; children: ReactNode }) {
  return (
    <label className="flex items-center gap-2">
      <RadioGroupItem value={value} />
      {children}
    </label>
  )
}

function countText(range: string, scope: EraseScope, count: number): string {
  return scope === 'moment' ? t('将删除 {0} 这一刻的全部屏幕记录，共 {1} 条。', range, count) : t('将删除 {0} 之间的全部屏幕记录，共 {1} 条。', range, count)
}

function resultText({ counts }: EraseRangeResponse): string {
  if (!counts || counts.observations === 0) return t('这段时间内没有已保存的屏幕记录。已经记下这段时间，之后不会再写入。')
  return t('已删除 {0} 条屏幕记录，以及 {1} 个不再被引用的内容块。', counts.observations, counts.blocks)
}

/** 会删什么：条数，以及由这些数据生成的内容哪些一并删除、哪些因为还有别的来源而保留。 */
function Plan({ plan, children }: { plan: PreviewEraseResponse; children: ReactNode }) {
  const removed = [...plan.deletedActivities, ...plan.deletedMemories]
  const retained = [...plan.retainedActivities, ...plan.retainedMemories]
  return (
    <>
      <p className="font-semibold">{children}</p>
      {plan.counts?.observations ? null : (
        <p>{t('这段时间内目前没有已保存的屏幕记录。继续删除会记下这段时间：还没有处理完的画面之后也不会写入。')}</p>
      )}
      <Impact title={t('由这些数据生成、将一并删除的内容（{0}）', removed.length)} items={removed} />
      <Impact title={t('只在这些数据里出现过、将一并删除的人物档案（{0}）', plan.deletedPeople.length)} items={plan.deletedPeople} />
      <Impact title={t('还有其他来源、会保留的内容（{0}）', retained.length)} items={retained} />
    </>
  )
}

const LISTED = 8

function Impact({ title, items }: { title: string; items: readonly { id: string; text: string }[] }) {
  if (items.length === 0) return null
  return (
    <div className="flex flex-col gap-0.5">
      <p className="font-medium">{title}</p>
      <ul className="list-inside list-disc marker:text-faint-foreground">
        {items.slice(0, LISTED).map((item) => (
          <li key={item.id} className="line-clamp-2">
            {item.text}
          </li>
        ))}
      </ul>
      {items.length > LISTED ? <p className="text-muted-foreground">{t('……以及另外 {0} 项', items.length - LISTED)}</p> : null}
    </div>
  )
}
