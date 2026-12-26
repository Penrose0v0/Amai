/** 一个问题和它的回答，以及能对它们做的事。 */
import { Check, Copy, RotateCw, Trash2, type LucideIcon } from 'lucide-react'
import { memo, type ReactNode } from 'react'
import { InlineError } from '@/components/states'
import { Button } from '@/components/ui/button'
import { Spinner } from '@/components/ui/feedback'
import { t, useLocale } from '@/lib/i18n'
import { cn } from '@/lib/utils'
import { AnswerText } from './answer'
import type { Turn } from './conversation'
import { failureText } from './failure-text'
import { Sources } from './sources'
import { useCopy } from './use-copy'

/** 能删除的部分：整轮，或只是回答。 */
export type Removable = 'turn' | 'answer'

interface TurnViewProps {
  turn: Turn
  /** 只有最后一轮能重试、重新生成：前面的已经是后面几轮的上文。 */
  isLast: boolean
  onRetry: () => void
  onRegenerate: () => void
  onRemove: (key: string, part: Removable) => void
}

/** 长对话里回答每增长一次只有最后一轮重新渲染，所以几个回调都要是稳定的。 */
export const TurnView = memo(function TurnView({ turn, isLast, onRetry, onRegenerate, onRemove }: TurnViewProps) {
  useLocale()
  const { key, question, status, answer } = turn
  const isRunning = status === 'searching' || status === 'writing'
  const isComplete = status === 'answered' && answer !== undefined && answer.text !== ''
  return (
    <div className="group/turn flex flex-col gap-3">
      {question ? (
        <div className="flex items-center justify-end gap-1.5 pl-8">
          {isRunning ? null : <TurnButton icon={Trash2} label={t('删除这个问题和它的回答')} hidden onClick={() => onRemove(key, 'turn')} />}
          <p className="min-w-0 rounded-card bg-selected px-[11px] py-2 text-body wrap-anywhere whitespace-pre-wrap select-text">
            <span className="sr-only select-none">{t('你的问题：')}</span>
            {question}
          </p>
        </div>
      ) : null}
      <div className="flex min-w-0 flex-col items-stretch gap-2">
        {answer?.text ? (
          <>
            <span className="sr-only">{t('Amai 的回答：')}</span>
            <AnswerText>{answer.text}</AnswerText>
          </>
        ) : null}
        <TurnStatus turn={turn} {...(isLast && question ? { onRetry } : {})} />
        {answer && !isRunning ? <Sources sources={answer.sources} /> : null}
        {answer?.text && !isRunning ? (
          <div className={cn('-ml-1.5 flex items-center gap-0.5', !isLast && 'opacity-0 group-hover/turn:opacity-100 focus-within:opacity-100 pointer-coarse:opacity-100')}>
            <CopyButton text={answer.text} />
            {isLast && isComplete && question ? <TurnButton icon={RotateCw} label={t('重新生成')} onClick={onRegenerate} /> : null}
            {answer.record || !question ? <TurnButton icon={Trash2} label={t('删除这条回答')} onClick={() => onRemove(key, question ? 'answer' : 'turn')} /> : null}
          </div>
        ) : null}
      </div>
    </div>
  )
})

/** 回答之外要说的：进行到哪一步，或者为什么没有回答。 */
function TurnStatus({ turn: { status, answer, usesMemory, error }, onRetry }: { turn: Turn; onRetry?: () => void }) {
  switch (status) {
    case 'searching':
      return <Progress>{usesMemory ? t('正在检索记忆…') : t('正在整理回答…')}</Progress>
    case 'writing':
      // 有了文字，它自己就是进度。
      return answer ? null : <Progress>{t('正在整理回答…')}</Progress>
    case 'stopped':
      return <Remark onRetry={onRetry}>{t('已停止')}</Remark>
    case 'unanswered':
      if (error === undefined) return <Remark onRetry={onRetry}>{t('这个问题还没有回答。')}</Remark>
      return <InlineError error={failureText(error)} {...(onRetry ? { onRetry } : {})} />
    case 'answered':
      if (answer?.text === '') return <Remark onRetry={onRetry}>{t('（模型没有给出回答）')}</Remark>
      // 重新生成没有成功，原来的回答还在。
      return error === undefined ? null : <InlineError error={failureText(error)} />
  }
}

function Progress({ children }: { children: ReactNode }) {
  return (
    <p className="flex items-center gap-2 text-body text-muted-foreground">
      <Spinner className="icon-13" />
      {children}
    </p>
  )
}

function Remark({ onRetry, children }: { onRetry: (() => void) | undefined; children: ReactNode }) {
  return (
    <p className="text-callout text-muted-foreground">
      {children}
      {onRetry ? (
        <Button variant="link" size="inline" className="ml-2 text-callout" onClick={onRetry}>
          {t('重试')}
        </Button>
      ) : null}
    </p>
  )
}

function CopyButton({ text }: { text: string }) {
  const { copied, copy } = useCopy()
  return <TurnButton icon={copied ? Check : Copy} label={copied ? t('已复制') : t('复制')} onClick={() => copy(text)} />
}

/**
 * `hidden`：指到这一轮、或用键盘走到时才显示。
 *
 * 名称用系统的提示（`title`）而不是 `Tooltip`：长对话里有几百个这样的按钮，每个都带一份状态太重。
 */
function TurnButton({ icon: Icon, label, hidden = false, onClick }: { icon: LucideIcon; label: string; hidden?: boolean; onClick: () => void }) {
  return (
    <Button
      variant="ghost"
      size="icon-small"
      aria-label={label}
      title={label}
      className={cn('rounded-control text-muted-foreground', hidden && 'opacity-0 group-hover/turn:opacity-100 focus-visible:opacity-100 pointer-coarse:opacity-100')}
      onClick={onClick}
    >
      <Icon className="icon-13" aria-hidden />
    </Button>
  )
}
