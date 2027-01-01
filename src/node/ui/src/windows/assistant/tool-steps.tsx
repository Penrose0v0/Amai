/** 一轮里用过的工具：执行时逐条显示，结束后收成一行，点开再看。 */
import { Ban, Check, ChevronRight, X } from 'lucide-react'
import { type ReactNode, useState } from 'react'
import { Spinner } from '@/components/ui/feedback'
import { type ToolCall, ToolStatus } from '@/gen/amai/node/v1/assistant_pb'
import { t } from '@/lib/i18n'
import { cn } from '@/lib/utils'
import { describeTool } from './tool-text'

/** 执行时最多显示最近这么多条：面板不大，回答要留得住位置。 */
const SHOWN = 5

interface ToolStepsProps {
  tools: readonly ToolCall[]
  /** 没有得到允许的操作。 */
  denied: readonly string[]
  isRunning: boolean
}

export function ToolSteps({ tools, denied, isRunning }: ToolStepsProps) {
  const [isExpanded, setExpanded] = useState(false)
  if (tools.length === 0 && denied.length === 0) return null
  const shown = isRunning ? tools.slice(-SHOWN) : isExpanded ? tools : []
  const earlier = isRunning ? tools.length - shown.length : 0
  return (
    <div className="flex min-w-0 flex-col items-start gap-1 text-sub text-muted-foreground">
      {earlier > 0 ? <p className="text-faint-foreground">{t('之前还有 {0} 步', earlier)}</p> : null}
      {!isRunning && tools.length > 0 ? (
        <button type="button" aria-expanded={isExpanded} className="flex items-center gap-1 rounded-control hover:text-foreground" onClick={() => setExpanded(!isExpanded)}>
          <ChevronRight className={cn('icon-12 transition-transform', isExpanded && 'rotate-90')} aria-hidden />
          {t('用了 {0} 次工具', tools.length)}
        </button>
      ) : null}
      {shown.length > 0 ? (
        <ul className="flex max-w-full flex-col gap-1">
          {shown.map((tool) => (
            <Step key={tool.id} icon={<StepIcon status={tool.status} />} text={describeTool(tool)} />
          ))}
        </ul>
      ) : null}
      {denied.length > 0 ? (
        <ul className="flex max-w-full flex-col gap-1">
          {denied.map((title, index) => (
            <Step key={index} icon={<Ban className="icon-12 text-warning" aria-hidden />} text={t('没有得到允许：{0}', title)} lines={2} />
          ))}
        </ul>
      ) : null}
    </div>
  )
}

function Step({ icon, text, lines = 1 }: { icon: ReactNode; text: string; lines?: 1 | 2 }) {
  return (
    <li className="flex max-w-full items-start gap-1.5" title={text}>
      <span className="flex h-(--line-sub) items-center">{icon}</span>
      <span className={cn('min-w-0', lines === 1 ? 'truncate' : 'line-clamp-2 wrap-anywhere')}>{text}</span>
    </li>
  )
}

function StepIcon({ status }: { status: ToolStatus }) {
  switch (status) {
    case ToolStatus.COMPLETED:
      return <Check className="icon-12 text-success" aria-label={t('已完成')} />
    case ToolStatus.FAILED:
      return <X className="icon-12 text-warning" aria-label={t('没有完成')} />
    default:
      return <Spinner className="icon-12" aria-label={t('正在执行')} />
  }
}
