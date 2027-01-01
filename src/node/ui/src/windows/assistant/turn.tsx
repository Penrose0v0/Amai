/** 一问一答，以及能对它做的事。 */
import { Check, Copy, Pencil, RotateCw, type LucideIcon } from 'lucide-react'
import { memo } from 'react'
import { Button } from '@/components/ui/button'
import { Spinner } from '@/components/ui/feedback'
import { type Exchange, ExchangeStatus, ToolStatus } from '@/gen/amai/node/v1/assistant_pb'
import { agentProblemText } from '@/lib/agent'
import { t, useLocale } from '@/lib/i18n'
import { cn } from '@/lib/utils'
import { AnswerText } from './answer'
import { isRunning } from './conversation'
import { SentFiles } from './files'
import { Sources } from './sources'
import { ToolSteps } from './tool-steps'
import { useCopy } from './use-copy'

interface TurnViewProps {
  /** 所在的对话：发送过的文件从那里取。 */
  session: string
  exchange: Exchange
  /** 发出之前被拦下的行在问题里写成的那一句，给模型看的。 */
  withheldLine: string
  /** 有操作在等用户批准。 */
  isWaiting: boolean
  /** 以前的内置助手留下的：没有执行的状态，也不能重新生成。 */
  isArchived: boolean
  isLast: boolean
  /** 只有最后一轮能重新生成、修改：前面的已经是后面几轮的上文。 */
  onRegenerate: (() => void) | undefined
  onEdit: ((exchange: Exchange) => void) | undefined
}

/** 长对话里回答每增长一次、每打一个字，只有最后一轮重新渲染。 */
export const TurnView = memo(function TurnView({ session, exchange, withheldLine, isWaiting, isArchived, isLast, onRegenerate, onEdit }: TurnViewProps) {
  useLocale()
  const { answer, files, tools, denied, sources } = exchange
  const running = isRunning(exchange)
  const activity = running ? activityText(exchange, isWaiting) : undefined
  const note = running || isArchived ? undefined : noteText(exchange, isLast)
  const question = withheldLine ? exchange.question.replaceAll(withheldLine, () => t('（这里含有密码一类的字样，没有发出）')) : exchange.question
  return (
    <div className="flex flex-col gap-3">
      <div className={cn('flex flex-col items-end gap-1.5 pl-8', exchange.status === ExchangeStatus.WAITING && 'opacity-60')}>
        <SentFiles session={session} files={files} />
        {question ? (
          <p className="max-w-full min-w-0 rounded-card bg-selected px-[11px] py-2 text-body wrap-anywhere whitespace-pre-wrap select-text">
            <span className="sr-only select-none">{t('你的问题：')}</span>
            {question}
          </p>
        ) : null}
      </div>
      <div className="flex min-w-0 flex-col items-stretch gap-2">
        <ToolSteps tools={tools} denied={denied} isRunning={running} />
        {answer ? (
          <>
            <span className="sr-only">{t('Amai 的回答：')}</span>
            <AnswerText session={isArchived ? undefined : session}>{answer}</AnswerText>
          </>
        ) : null}
        {activity ? (
          <p className={cn('flex items-center gap-2 text-muted-foreground', answer ? 'text-sub' : 'text-body')}>
            <Spinner className="icon-13" />
            {activity}
          </p>
        ) : null}
        {note ? <p className={cn('wrap-anywhere text-muted-foreground', answer ? 'text-sub' : 'text-body')}>{note}</p> : null}
        {running ? null : <Sources sources={sources} />}
        {!running && (answer || onRegenerate || onEdit) ? (
          <div className="-ml-1.5 flex items-center gap-0.5">
            {answer ? <CopyButton text={answer} /> : null}
            {onEdit ? <TurnButton icon={Pencil} label={t('修改问题')} onClick={() => onEdit(exchange)} /> : null}
            {onRegenerate ? <TurnButton icon={RotateCw} label={t('重新生成')} onClick={onRegenerate} /> : null}
          </div>
        ) : null}
      </div>
    </div>
  )
})

/** 正在做什么。有工具在用、有文字出来时，它们自己就是进度。 */
function activityText({ status, answer, tools }: Exchange, isWaiting: boolean): string | undefined {
  if (status === ExchangeStatus.SENDING) return t('正在发送…')
  if (status === ExchangeStatus.WAITING) return t('已收到，做完手上这一步就看')
  if (isWaiting) return t('等待你的批准')
  const isUsingTools = tools.some((tool) => tool.status !== ToolStatus.COMPLETED && tool.status !== ToolStatus.FAILED)
  return answer === '' && !isUsingTools ? t('正在思考…') : undefined
}

/** 没有正常完成时的说明。 */
function noteText({ status, answer, problem }: Exchange, isLast: boolean): string | undefined {
  switch (status) {
    case ExchangeStatus.INTERRUPTED:
      return t('已停止。')
    case ExchangeStatus.FAILED:
      return problem ? agentProblemText(problem) : t('没有得到回答。')
    default:
      // 还没有说什么用户就接着说了：一起回答在后面。
      return answer === '' && isLast ? t('（没有给出回答）') : undefined
  }
}

function CopyButton({ text }: { text: string }) {
  const { copied, copy } = useCopy()
  return <TurnButton icon={copied ? Check : Copy} label={copied ? t('已复制') : t('复制')} onClick={() => copy(text)} />
}

/** 名称用系统的提示（`title`）而不是 `Tooltip`：长对话里有几百个这样的按钮，每个都带一份状态太重。 */
function TurnButton({ icon: Icon, label, onClick }: { icon: LucideIcon; label: string; onClick: () => void }) {
  return (
    <Button variant="ghost" size="icon-small" aria-label={label} title={label} className="rounded-control text-muted-foreground" onClick={onClick}>
      <Icon className="icon-13" aria-hidden />
    </Button>
  )
}
