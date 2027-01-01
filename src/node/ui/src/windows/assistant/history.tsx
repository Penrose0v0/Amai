/** 之前的对话：打开一段接着问，或删掉一段。 */
import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query'
import { History, Trash2 } from 'lucide-react'
import { type KeyboardEvent, useEffect, useRef, useState } from 'react'
import { ErrorState, LoadingState } from '@/components/states'
import { Button } from '@/components/ui/button'
import { ConfirmDialog } from '@/components/ui/dialog'
import { Spinner, Tooltip } from '@/components/ui/feedback'
import { Popover, PopoverContent, PopoverTrigger } from '@/components/ui/menu'
import { AssistantService, type Conversation, type ConversationSummary } from '@/gen/amai/node/v1/assistant_pb'
import { agentProblemText } from '@/lib/agent'
import { formatRelative, toDate } from '@/lib/format'
import { t } from '@/lib/i18n'
import { call, invalidate, rpcQuery } from '@/lib/rpc'
import { cn } from '@/lib/utils'

interface HistoryMenuProps {
  open: boolean
  onOpenChange: (open: boolean) => void
  /** 正在看的那一段。 */
  current: Conversation | undefined
  onSelect: (conversation: ConversationSummary) => void
  /** 正在看的那一段刚被删掉。 */
  onCurrentRemoved: () => void
  /** 关上之后键盘回到输入框。 */
  onClosed: () => void
}

export function HistoryMenu({ open, onOpenChange, onClosed, ...list }: HistoryMenuProps) {
  return (
    <Popover open={open} onOpenChange={onOpenChange}>
      <Tooltip content={t('查看历史对话')}>
        <PopoverTrigger asChild>
          <Button size="icon-small" aria-label={t('查看历史对话')}>
            <History className="icon-12" aria-hidden />
          </Button>
        </PopoverTrigger>
      </Tooltip>
      <PopoverContent
        align="start"
        className="w-[min(320px,calc(100vw-24px))] p-1.5 focus-visible:outline-none"
        aria-label={t('对话历史')}
        onKeyDown={moveBetweenRows}
        onCloseAutoFocus={(event) => {
          event.preventDefault()
          onClosed()
        }}
      >
        <HistoryList {...list} />
      </PopoverContent>
    </Popover>
  )
}

/** 有正在执行的对话时，列表开着期间隔这么久（毫秒）重读一次：别的对话执行完了没有变更通知。 */
const REREAD = 5000

/** Agent 的与以前的内置助手留下的各有各的标识。 */
const keyOf = ({ id, archived }: Pick<ConversationSummary, 'id' | 'archived'>) => `${archived ? 'archive' : 'agent'}:${id}`

function HistoryList({ current, onSelect, onCurrentRemoved }: Pick<HistoryMenuProps, 'current' | 'onSelect' | 'onCurrentRemoved'>) {
  const client = useQueryClient()
  // 对话没有变更通知：每次打开都重读一遍，期间先显示上次的。
  const { data, error, refetch } = useQuery({
    ...rpcQuery(AssistantService.method.listConversations, {}),
    refetchOnMount: 'always',
    refetchInterval: ({ state }) => (state.data?.conversations.some(({ running }) => running) ? REREAD : false),
  })
  const [removing, setRemoving] = useState<ConversationSummary>()
  const remove = useMutation({
    mutationFn: async ({ id, archived }: ConversationSummary) => {
      const { problem } = await call(AssistantService.method.deleteConversation, { id, archived })
      return problem && agentProblemText(problem)
    },
    onSuccess: async (problem, removed) => {
      if (problem) return
      setRemoving(undefined)
      if (current && keyOf(removed) === keyOf(current)) onCurrentRemoved()
      await invalidate(client, AssistantService)
    },
  })
  const list = useRef<HTMLUListElement>(null)
  const conversations = data?.conversations
  // 焦点所在的那一行刚被删掉：留在列表里，方向键接着能用。
  useEffect(() => {
    if (document.activeElement === document.body) list.current?.focus()
  }, [conversations])

  if (!conversations) return error ? <ErrorState title={t('对话历史没有读出来')} error={error} onRetry={() => void refetch()} className="py-6" /> : <LoadingState className="py-8" />
  if (conversations.length === 0) return <p className="px-2 py-6 text-center text-callout text-muted-foreground">{t('还没有对话')}</p>
  return (
    <>
      <ul ref={list} tabIndex={-1} className="flex flex-col focus-visible:outline-none">
        {conversations.map((conversation) => (
          <HistoryRow
            key={keyOf(conversation)}
            conversation={conversation}
            isCurrent={current !== undefined && keyOf(conversation) === keyOf(current)}
            onSelect={() => onSelect(conversation)}
            onRemove={() => setRemoving(conversation)}
          />
        ))}
      </ul>
      {removing ? (
        <ConfirmDialog
          open
          onOpenChange={() => {
            setRemoving(undefined)
            remove.reset()
          }}
          title={t('删除这个对话？')}
          description={t('「{0}」此操作无法撤销。', removing.title)}
          confirmLabel={t('删除')}
          destructive
          pending={remove.isPending}
          error={remove.error ? t('操作没有完成，请重试。') : remove.data}
          onConfirm={() => remove.mutate(removing)}
        />
      ) : null}
    </>
  )
}

interface HistoryRowProps {
  conversation: ConversationSummary
  isCurrent: boolean
  onSelect: () => void
  onRemove: () => void
}

function HistoryRow({ conversation: { title, updateTime, running }, isCurrent, onSelect, onRemove }: HistoryRowProps) {
  const updated = toDate(updateTime)
  return (
    <li className={cn('group/row relative flex items-center rounded-control focus-within:bg-accent hover:bg-accent', isCurrent && 'bg-selected hover:bg-selected')}>
      {/* 焦点在哪一行由整行的底色表示，和菜单一样。 */}
      <button
        type="button"
        data-session
        className="flex min-w-0 flex-1 items-baseline gap-3 px-2 py-1.5 text-left focus-visible:outline-none"
        aria-current={isCurrent || undefined}
        onClick={onSelect}
        onKeyDown={(event) => {
          // macOS 上缺省时 Tab 走不到按钮：在这一行按删除键也可以，同样先确认。
          if ((event.key !== 'Backspace' && event.key !== 'Delete') || running) return
          event.preventDefault()
          onRemove()
        }}
      >
        <span className="min-w-0 flex-1 truncate text-callout">{title}</span>
        {running ? (
          <Spinner className="icon-12 shrink-0 self-center" aria-label={t('正在执行')} />
        ) : updated ? (
          <span className="shrink-0 text-caption text-faint-foreground tabular-nums group-focus-within/row:invisible group-hover/row:invisible">{formatRelative(updated, undefined, true)}</span>
        ) : null}
      </button>
      {/* 正在执行的不能删。 */}
      {running ? null : (
        <Button
          variant="ghost"
          size="icon-small"
          className="absolute right-1 rounded-control text-muted-foreground opacity-0 group-focus-within/row:opacity-100 group-hover/row:opacity-100 pointer-coarse:opacity-100"
          aria-label={t('删除「{0}」', title)}
          title={t('删除')}
          onClick={onRemove}
        >
          <Trash2 className="icon-12" aria-hidden />
        </Button>
      )}
    </li>
  )
}

/** 上下方向键在各段对话之间走。 */
function moveBetweenRows(event: KeyboardEvent<HTMLElement>) {
  const step = event.key === 'ArrowDown' ? 1 : event.key === 'ArrowUp' ? -1 : 0
  // 确认删除的对话框也是列表的一部分，它里面的按键同样会传到这里。
  if (step === 0 || !(event.target instanceof Node && event.currentTarget.contains(event.target))) return
  const rows = [...event.currentTarget.querySelectorAll<HTMLElement>('[data-session]')]
  const at = rows.findIndex((row) => row.parentElement?.contains(document.activeElement))
  const next = rows[at < 0 ? 0 : at + step]
  if (!next) return
  event.preventDefault()
  next.focus()
}
