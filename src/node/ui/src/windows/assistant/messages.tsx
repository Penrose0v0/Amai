import { ArrowDown } from 'lucide-react'
import { useDeferredValue, useLayoutEffect } from 'react'
import { Button } from '@/components/ui/button'
import type { Conversation, Exchange } from '@/gen/amai/node/v1/assistant_pb'
import { t } from '@/lib/i18n'
import { isRunning } from './conversation'
import { dragsPanel } from './panel'
import { TurnView } from './turn'
import { useFollowing } from './use-following'

/** 打开一段对话时先画最后这么多轮，已经超过一屏；更早的随后补上，几百轮的对话也能立刻看到。 */
const FIRST_SHOWN = 12

interface MessagesProps {
  conversation: Conversation
  isBusy: boolean
  /** 有操作在等用户批准。 */
  isWaiting: boolean
  /** 现在不能重新生成时没有。只交给最后一轮。 */
  onRegenerate: (() => void) | undefined
  onEdit: ((exchange: Exchange) => void) | undefined
}

/** 一段对话里的全部问答。换一段对话时整个换掉（使用处给 `key`），滚动位置随之重来。 */
export function Messages({ conversation, isBusy, isWaiting, onRegenerate, onEdit }: MessagesProps) {
  const { id: session, exchanges, withheldLine, archived } = conversation
  const { viewport, content, onScroll, follow, isAway } = useFollowing()
  const last = exchanges.at(-1)
  const shown = useDeferredValue(exchanges.length, FIRST_SHOWN)

  // 刚提了一个问题：不管之前翻到哪里，都回到最下面。
  useLayoutEffect(follow, [follow, last?.id])

  return (
    <div className="relative min-h-0 flex-1">
      {/* `relative`：只给读屏的文字是绝对定位的，要由这里裁掉，否则整个窗口会变得可以滚动。 */}
      <div ref={viewport} onScroll={onScroll} className="assistant-scroll relative h-full overflow-y-auto overscroll-contain">
        <div ref={content} role="log" aria-busy={isBusy} {...dragsPanel()} className="flex min-h-full flex-col gap-4 px-4 py-3.5">
          {exchanges.slice(-shown).map((exchange) => (
            <TurnView
              key={exchange.id}
              session={session}
              exchange={exchange}
              withheldLine={withheldLine}
              isWaiting={isWaiting && isRunning(exchange)}
              isArchived={archived}
              isLast={exchange === last}
              onRegenerate={exchange === last ? onRegenerate : undefined}
              onEdit={exchange === last ? onEdit : undefined}
            />
          ))}
        </div>
      </div>
      {isAway ? (
        <Button className="absolute bottom-2 left-1/2 h-7 -translate-x-1/2 rounded-full bg-popover px-3 shadow-popover hover:bg-popover" onClick={follow}>
          <ArrowDown className="icon-12" aria-hidden />
          {t('回到最新')}
        </Button>
      ) : null}
    </div>
  )
}
