import { useMutation } from '@tanstack/react-query'
import { ArrowDown } from 'lucide-react'
import { useCallback, useDeferredValue, useLayoutEffect, useState } from 'react'
import { Button } from '@/components/ui/button'
import { ConfirmDialog } from '@/components/ui/dialog'
import { errorText } from '@/lib/errors'
import { t } from '@/lib/i18n'
import { type Conversation, type ConversationState, isAnswering } from './conversation'
import { dragsPanel } from './panel'
import { type Removable, TurnView } from './turn'
import { useFollowing } from './use-following'

/** 打开一段对话时先画最后这么多轮，已经超过一屏；更早的随后补上，几百轮的对话也能立刻看到。 */
const FIRST_SHOWN = 12

interface MessagesProps {
  conversation: Conversation
  state: ConversationState
  attachScreen: boolean
  onRemoved: () => void
}

/** 一段对话里的全部问答。换一段对话时整个换掉（使用处给 `key`），滚动位置随之重来。 */
export function Messages({ conversation, state, attachScreen, onRemoved }: MessagesProps) {
  const { turns } = state
  const { viewport, content, onScroll, follow, isAway } = useFollowing()
  const last = turns.at(-1)
  const shown = useDeferredValue(turns.length, FIRST_SHOWN)

  // 刚提了一个问题：不管之前翻到哪里，都回到最下面。
  useLayoutEffect(follow, [follow, last?.key])

  const retry = useCallback(() => conversation.retry(attachScreen), [conversation, attachScreen])
  const regenerate = useCallback(() => conversation.regenerate(), [conversation])
  const [removing, setRemoving] = useState<{ turn: string; part: Removable }>()
  const askToRemove = useCallback((turn: string, part: Removable) => setRemoving({ turn, part }), [])

  return (
    <div className="relative min-h-0 flex-1">
      <div ref={viewport} onScroll={onScroll} className="assistant-scroll h-full overflow-y-auto overscroll-contain">
        <div ref={content} role="log" aria-busy={isAnswering(state)} {...dragsPanel()} className="flex min-h-full flex-col gap-4 px-4 py-3.5">
          {turns.slice(-shown).map((turn) => (
            <TurnView key={turn.key} turn={turn} isLast={turn === last} onRetry={retry} onRegenerate={regenerate} onRemove={askToRemove} />
          ))}
        </div>
      </div>
      {isAway ? (
        <Button className="absolute bottom-2 left-1/2 h-7 -translate-x-1/2 rounded-full bg-popover px-3 shadow-popover hover:bg-popover" onClick={follow}>
          <ArrowDown className="icon-12" aria-hidden />
          {t('回到最新')}
        </Button>
      ) : null}
      {removing ? <RemoveDialog conversation={conversation} {...removing} onClose={() => setRemoving(undefined)} onRemoved={onRemoved} /> : null}
    </div>
  )
}

interface RemoveDialogProps {
  conversation: Conversation
  turn: string
  part: Removable
  onClose: () => void
  onRemoved: () => void
}

function RemoveDialog({ conversation, turn, part, onClose, onRemoved }: RemoveDialogProps) {
  const remove = useMutation({
    mutationFn: () => (part === 'answer' ? conversation.removeAnswer(turn) : conversation.removeTurn(turn)),
    onSuccess: () => {
      onClose()
      onRemoved()
    },
  })
  return (
    <ConfirmDialog
      open
      onOpenChange={onClose}
      title={part === 'answer' ? t('删除这条回答？') : t('删除这个问题和它的回答？')}
      description={t('此操作无法撤销。')}
      confirmLabel={t('删除')}
      destructive
      pending={remove.isPending}
      error={remove.error ? errorText(remove.error) : undefined}
      onConfirm={() => remove.mutate()}
    />
  )
}
