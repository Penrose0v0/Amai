/** 一轮里用过的工具：执行时逐条显示，结束后收成一行，点开再看；每一条也能点开，看完整的命令与输出。 */
import { Ban, Check, ChevronRight, Copy, X } from 'lucide-react'
import { type ReactNode, useState } from 'react'
import { Button } from '@/components/ui/button'
import { Spinner } from '@/components/ui/feedback'
import { type ToolCall, ToolStatus } from '@/gen/amai/node/v1/assistant_pb'
import { t } from '@/lib/i18n'
import { scrollableByKeyboard } from '@/lib/keyboard-scrolling'
import { cn } from '@/lib/utils'
import { describeTool } from './tool-text'
import { useCopy } from './use-copy'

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
        <ul className="flex max-w-full flex-col">
          {shown.map((tool) => (
            <Step key={tool.id} icon={<StepIcon status={tool.status} />} text={describeTool(tool)} detail={tool.detail} result={tool.result} />
          ))}
        </ul>
      ) : null}
      {denied.length > 0 ? (
        <ul className="flex max-w-full flex-col">
          {denied.map((title, index) => (
            <Step key={index} icon={<Ban className="icon-12 text-warning" aria-hidden />} text={t('没有得到允许：{0}', title)} />
          ))}
        </ul>
      ) : null}
    </div>
  )
}

interface StepProps {
  icon: ReactNode
  text: string
  /** 完整的命令或参数，与它的输出。 */
  detail?: string
  result?: string
}

/** 一行，放不下时截短；点开看全部。 */
function Step({ icon, text, detail = '', result = '' }: StepProps) {
  const [isOpen, setOpen] = useState(false)
  return (
    <li className="flex max-w-full min-w-0 flex-col gap-1">
      <button
        type="button"
        aria-expanded={isOpen}
        title={isOpen ? undefined : text}
        className="flex max-w-full items-start gap-1.5 rounded-control py-1 text-left hover:text-foreground"
        onClick={() => setOpen(!isOpen)}
      >
        <span className="flex h-(--line-sub) items-center">{icon}</span>
        <span className={cn('min-w-0', isOpen ? 'wrap-anywhere' : 'truncate')}>{text}</span>
      </button>
      {isOpen && detail && detail !== text ? <Output label={t('完整内容')}>{detail}</Output> : null}
      {isOpen && result ? <Output label={t('输出')}>{result}</Output> : null}
    </li>
  )
}

function Output({ label, children }: { label: string; children: string }) {
  const { copied, copy } = useCopy()
  return (
    <div className="group/output relative ml-[18px] rounded-compact bg-secondary">
      <p className="px-2.5 pt-1.5 text-caption text-faint-foreground select-none">{label}</p>
      {/* 从左到右排：里面有阿拉伯文、希伯来文时，命令的次序不能变。 */}
      <pre ref={scrollableByKeyboard} dir="ltr" className="max-h-[200px] overflow-y-auto overscroll-contain px-2.5 pt-0.5 pb-2 font-mono text-sub wrap-anywhere whitespace-pre-wrap select-text">
        {children}
      </pre>
      <Button
        variant="ghost"
        size="icon-small"
        className="absolute top-1 right-1 rounded-control bg-popover opacity-0 group-hover/output:opacity-100 hover:bg-popover focus-visible:opacity-100"
        aria-label={copied ? t('已复制') : t('复制「{0}」', label)}
        title={copied ? t('已复制') : t('复制')}
        onClick={() => copy(children)}
      >
        {copied ? <Check className="icon-12" aria-hidden /> : <Copy className="icon-12" aria-hidden />}
      </Button>
    </div>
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
