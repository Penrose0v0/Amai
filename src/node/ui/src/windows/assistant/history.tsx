/** 之前的对话：打开一段接着问，或删掉一段。 */
import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query'
import { History, Trash2 } from 'lucide-react'
import { type KeyboardEvent, useEffect, useRef, useState } from 'react'
import { ErrorState, LoadingState } from '@/components/states'
import { Button } from '@/components/ui/button'
import { ConfirmDialog } from '@/components/ui/dialog'
import { Tooltip } from '@/components/ui/feedback'
import { Popover, PopoverContent, PopoverTrigger } from '@/components/ui/menu'
import { AssistantService, type AssistantSessionSummary } from '@/gen/amai/v1/assistant_pb'
import { errorText } from '@/lib/errors'
import { formatRelative, toDate } from '@/lib/format'
import { t } from '@/lib/i18n'
import { call, invalidate, rpcQuery } from '@/lib/rpc'
import { cn } from '@/lib/utils'

interface HistoryMenuProps {
  open: boolean
  onOpenChange: (open: boolean) => void
  /** 正在看的那一段。 */
  current: string
  onSelect: (id: string) => void
  onRemoved: (id: string) => void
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

function HistoryList({ current, onSelect, onRemoved }: Pick<HistoryMenuProps, 'current' | 'onSelect' | 'onRemoved'>) {
  const client = useQueryClient()
  // Hub 不为对话发变更通知：每次打开都重读一遍，期间先显示上次的。
  const { data, error, refetch } = useQuery({ ...rpcQuery(AssistantService.method.listAssistantSessions, {}), refetchOnMount: 'always' })
  const [removing, setRemoving] = useState<AssistantSessionSummary>()
  const remove = useMutation({
    mutationFn: (id: string) => call(AssistantService.method.deleteAssistantSession, { sessionId: id }),
    onSuccess: async (_, id) => {
      setRemoving(undefined)
      onRemoved(id)
      await invalidate(client, AssistantService)
    },
  })
  const list = useRef<HTMLUListElement>(null)
  const sessions = data?.sessions
  // 焦点所在的那一行刚被删掉：留在列表里，方向键接着能用。
  useEffect(() => {
    if (document.activeElement === document.body) list.current?.focus()
  }, [sessions])

  if (!sessions) return error ? <ErrorState title={t('对话历史没有读出来')} error={error} onRetry={() => void refetch()} className="py-6" /> : <LoadingState className="py-8" />
  if (sessions.length === 0) return <p className="px-2 py-6 text-center text-callout text-muted-foreground">{t('还没有对话')}</p>
  return (
    <>
      <ul ref={list} tabIndex={-1} className="flex flex-col focus-visible:outline-none">
        {sessions.map((session) => (
          <HistoryRow key={session.id} session={session} isCurrent={session.id === current} onSelect={() => onSelect(session.id)} onRemove={() => setRemoving(session)} />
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
          error={remove.error ? errorText(remove.error) : undefined}
          onConfirm={() => remove.mutate(removing.id)}
        />
      ) : null}
    </>
  )
}

interface HistoryRowProps {
  session: AssistantSessionSummary
  isCurrent: boolean
  onSelect: () => void
  onRemove: () => void
}

function HistoryRow({ session, isCurrent, onSelect, onRemove }: HistoryRowProps) {
  const updated = toDate(session.updateTime)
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
          if (event.key !== 'Backspace' && event.key !== 'Delete') return
          event.preventDefault()
          onRemove()
        }}
      >
        <span className="min-w-0 flex-1 truncate text-callout">{session.title}</span>
        {updated ? (
          <span className="shrink-0 text-caption text-faint-foreground tabular-nums group-focus-within/row:invisible group-hover/row:invisible">{formatRelative(updated, undefined, true)}</span>
        ) : null}
      </button>
      <Button
        variant="ghost"
        size="icon-small"
        className="absolute right-1 rounded-control text-muted-foreground opacity-0 group-focus-within/row:opacity-100 group-hover/row:opacity-100 pointer-coarse:opacity-100"
        aria-label={t('删除「{0}」', session.title)}
        title={t('删除')}
        onClick={onRemove}
      >
        <Trash2 className="icon-12" aria-hidden />
      </Button>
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
