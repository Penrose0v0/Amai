/**
 * 等用户决定的操作，钉在输入框上方，一次一项；以及用户选过"一段时间内允许"、还没有到期的。
 *
 * 没有默认按键，也不拿走键盘焦点：正在打字时按下的回车不会批准任何事。
 */
import { useMutation } from '@tanstack/react-query'
import { Hand, MousePointerClick } from 'lucide-react'
import { type ReactNode, useEffect, useId, useLayoutEffect, useRef, useState } from 'react'
import { Button } from '@/components/ui/button'
import { ApprovalChoice, AssistantService, type PendingApproval, type WatchApprovalsResponse } from '@/gen/amai/node/v1/assistant_pb'
import type { DeviceLease } from '@/gen/amai/v1/device_control_pb'
import { toDate } from '@/lib/format'
import { t } from '@/lib/i18n'
import { scrollableByKeyboard } from '@/lib/keyboard-scrolling'
import { call } from '@/lib/rpc'
import { useWatch } from '@/lib/streams'
import { describeApproval, describeLease } from './approval-text'
import { useCountdown } from './use-countdown'

/** 一项出现之后，按钮过这么久（毫秒）才响应：正要点别处的一下可能落在上面。 */
const ARMING = 600

const MIN_DETAIL_HEIGHT = 48

type Approvals = Pick<WatchApprovalsResponse, 'approvals' | 'leases'>

export function useApprovals(): Approvals {
  const [state, setState] = useState<Approvals>({ approvals: [], leases: [] })
  useWatch(AssistantService.method.watchApprovals, {}, setState)
  return state
}

interface ApprovalCardsProps {
  approvals: readonly PendingApproval[]
  /** 面板每次出现都不同；没有显示时为 undefined。面板常常是为了这一项才出现的，要从看得见时算起。 */
  shownAs: string | undefined
  /** 没能把决定送到。 */
  onError: (message: string) => void
  onDecided: () => void
}

export function ApprovalCards({ approvals, shownAs, onError, onDecided }: ApprovalCardsProps) {
  /** 正在显示的一项：后来的不会把它换下去。 */
  const [current, setCurrent] = useState<string>()
  const approval = approvals.find(({ id }) => id === current) ?? approvals[0]
  if (approval && approval.id !== current) setCurrent(approval.id)
  if (!approval) return null
  // 换一项就整个换掉：焦点不会留在同一个位置的按钮上，接着按下去批准了下一项。
  return <ApprovalCard key={approval.id} approval={approval} others={approvals.length - 1} shownAs={shownAs} onError={onError} onDecided={onDecided} />
}

function ApprovalCard({ approval, others, shownAs, onError, onDecided }: { approval: PendingApproval; others: number } & Omit<ApprovalCardsProps, 'approvals'>) {
  const heading = useId()
  const isArmed = useArmed(shownAs)
  const { title, detail, note, longer, canAllow } = describeApproval(approval)
  const decision = useMutation({
    mutationFn: (choice: ApprovalChoice) => call(AssistantService.method.decideApproval, { id: approval.id, choice }),
    onSuccess: onDecided,
    onError: () => onError(t('没能把你的决定送到。没有收到决定的操作不会执行。')),
  })
  // 决定送到之后这一项很快就会从列表里消失，在那之前不能再改。
  const disabled = !isArmed || decision.isPending || decision.isSuccess
  const decide = (choice: ApprovalChoice) => () => decision.mutate(choice)
  return (
    <section
      aria-labelledby={heading}
      className="mx-3.5 mt-2 flex min-h-0 flex-col gap-2 overflow-y-auto overscroll-contain rounded-row border border-warning/45 bg-black/35 p-3 text-callout"
    >
      <div className="flex shrink-0 items-start gap-1.5">
        <Hand className="relative top-px icon-14 text-warning" aria-hidden />
        <h2 id={heading} role="alert" className="min-w-0 flex-1 font-semibold wrap-anywhere">
          {title}
        </h2>
        <Countdown until={toDate(approval.expireTime)} title={t('到时间没有回答，按拒绝处理')} />
      </div>
      {detail ? <Detail>{detail}</Detail> : null}
      {note ? <Caption>{note}</Caption> : null}
      <div className="flex shrink-0 flex-wrap items-center gap-2">
        <Button size="medium" disabled={disabled} onClick={decide(ApprovalChoice.DENY)}>
          {t('拒绝')}
        </Button>
        {canAllow ? (
          // 一行放不下时两个允许的按钮一起换到下一行，仍然靠右。
          <div className="ml-auto flex flex-wrap justify-end gap-2">
            {longer ? (
              <Button size="medium" title={longer.meaning} disabled={disabled} onClick={decide(ApprovalChoice.LONGER)}>
                {longer.title}
              </Button>
            ) : null}
            <Button size="medium" variant="primary" disabled={disabled} onClick={decide(ApprovalChoice.ONCE)}>
              {t('允许一次')}
            </Button>
          </div>
        ) : null}
      </div>
      {canAllow && longer ? <Caption>{t('「{0}」：{1}', longer.title, longer.meaning)}</Caption> : null}
      {others > 0 ? <Caption>{t('还有 {0} 项等待批准', others)}</Caption> : null}
    </section>
  )
}

/** 从看得见这一项起过了一会儿。面板收起再出现时重新算。 */
function useArmed(shownAs: string | undefined): boolean {
  const [armed, setArmed] = useState<string>()
  useEffect(() => {
    if (shownAs === undefined) return
    const timer = setTimeout(() => setArmed(shownAs), ARMING)
    return () => {
      clearTimeout(timer)
      setArmed(undefined)
    }
  }, [shownAs])
  return shownAs !== undefined && armed === shownAs
}

/** 操作的全部内容。放不下时可以滚动，并且说明还有：不能让人以为看到的就是全部。 */
function Detail({ children }: { children: string }) {
  const area = useRef<HTMLDivElement>(null)
  const [overflows, setOverflows] = useState(false)
  useLayoutEffect(() => {
    const element = area.current
    if (!element) return
    const update = () => {
      // 面板很矮时它先变矮，但至少看得到两行；内容本来就不到两行时不留空白。
      element.style.minHeight = `${Math.min(MIN_DETAIL_HEIGHT, element.firstElementChild?.clientHeight ?? 0)}px`
      setOverflows(element.scrollHeight > element.clientHeight)
    }
    update()
    const observer = new ResizeObserver(update)
    for (const part of [element, ...element.children]) observer.observe(part)
    const release = scrollableByKeyboard(element)
    return () => {
      observer.disconnect()
      release?.()
    }
  }, [children])
  return (
    <>
      <div ref={area} role="group" aria-label={t('操作的全部内容')} className="max-h-[150px] overflow-y-auto overscroll-contain rounded-compact bg-black/30">
        {/* 从左到右排：里面有阿拉伯文、希伯来文时，命令的次序不能变。 */}
        <pre dir="ltr" className="px-2 py-1.5 font-mono text-sub leading-[1.45] wrap-anywhere whitespace-pre-wrap select-text">
          {children}
        </pre>
      </div>
      {overflows ? <Caption>{t('内容较长，请滚动看完再决定。')}</Caption> : null}
    </>
  )
}

function Caption({ children }: { children: ReactNode }) {
  return <p className="shrink-0 text-sub wrap-anywhere text-muted-foreground">{children}</p>
}

function Countdown({ until, title }: { until: Date | undefined; title?: string }) {
  const left = useCountdown(until)
  return (
    <span role="timer" title={title} className="shrink-0 text-muted-foreground tabular-nums">
      {left}
    </span>
  )
}

/** 看得见，随时可以停。 */
export function ActiveLeases({ leases, onError }: { leases: readonly DeviceLease[]; onError: (message: string) => void }) {
  const stop = useMutation({
    mutationFn: ({ principal, deviceId, capability }: DeviceLease) => call(AssistantService.method.stopLease, { principal, deviceId, capability }),
    onError: () => onError(t('操作没有完成，请重试。')),
  })
  if (leases.length === 0) return null
  return (
    <ul aria-label={t('一段时间内允许的操作')} className="flex max-h-[84px] shrink-0 flex-col gap-1 overflow-y-auto px-4 pt-1.5">
      {leases.map((lease) => {
        const text = describeLease(lease)
        return (
          <li key={`${lease.principal}\n${lease.deviceId}\n${lease.capability}`} className="flex items-center gap-1.5 text-sub">
            <MousePointerClick className="icon-13 text-warning" aria-hidden />
            <span className="truncate" title={text}>
              {text}
            </span>
            <Countdown until={toDate(lease.expireTime)} />
            <Button className="ml-auto" aria-label={t('停止：{0}', text)} disabled={stop.isPending} onClick={() => stop.mutate(lease)}>
              {t('停止')}
            </Button>
          </li>
        )
      })}
    </ul>
  )
}
