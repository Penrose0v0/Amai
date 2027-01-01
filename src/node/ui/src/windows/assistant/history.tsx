/** 之前的对话：找到一段，打开接着问，改名，或删掉。 */
import { keepPreviousData, useMutation, useQuery, useQueryClient } from '@tanstack/react-query'
import { History, type LucideIcon, Pencil, Trash2 } from 'lucide-react'
import { type KeyboardEvent, useEffect, useRef, useState } from 'react'
import { ErrorState, InlineError, LoadingState } from '@/components/states'
import { SearchField } from '@/components/toolbar'
import { Button } from '@/components/ui/button'
import { ConfirmDialog } from '@/components/ui/dialog'
import { Spinner, Tooltip } from '@/components/ui/feedback'
import { Input } from '@/components/ui/input'
import { Popover, PopoverContent, PopoverTrigger } from '@/components/ui/menu'
import { AssistantService, type Conversation, type ConversationSummary } from '@/gen/amai/node/v1/assistant_pb'
import { agentProblemText } from '@/lib/agent'
import { formatRelative, toDate } from '@/lib/format'
import { t } from '@/lib/i18n'
import { isComposing } from '@/lib/platform'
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
        className="flex w-[min(340px,calc(100vw-24px))] flex-col overflow-hidden p-1.5 focus-visible:outline-none"
        aria-label={t('对话历史')}
        onKeyDown={moveBetweenRows}
        onEscapeKeyDown={(event) => {
          // 先清空正在找的、放弃正在改的名称，再按一次才关上。
          const { target } = event
          if (isComposing(event) || (target instanceof HTMLInputElement && (target.dataset.renaming !== undefined || target.value !== ''))) event.preventDefault()
        }}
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

/** 停下来这么久（毫秒）才去找：内容在 Agent 那边，不必每个字都问一次。 */
const PAUSE = 250

/** Agent 的与以前的内置助手留下的各有各的标识。 */
const keyOf = ({ id, archived }: Pick<ConversationSummary, 'id' | 'archived'>) => `${archived ? 'archive' : 'agent'}:${id}`

function HistoryList({ current, onSelect, onCurrentRemoved }: Pick<HistoryMenuProps, 'current' | 'onSelect' | 'onCurrentRemoved'>) {
  const client = useQueryClient()
  const [typed, setTyped] = useState('')
  const [query, setQuery] = useState('')
  useEffect(() => {
    const timer = setTimeout(() => setQuery(typed.trim()), PAUSE)
    return () => clearTimeout(timer)
  }, [typed])
  // 对话没有变更通知：每次打开都重读一遍，期间先显示上次的。
  const { data, error, refetch } = useQuery({
    ...rpcQuery(AssistantService.method.listConversations, { query }),
    placeholderData: keepPreviousData,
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
  /** 正在改名的一段。 */
  const [renaming, setRenaming] = useState<string>()
  const rename = useMutation({
    mutationFn: async ({ id, title }: { id: string; title: string }) => {
      const { problem } = await call(AssistantService.method.renameConversation, { id, title })
      if (!problem) await invalidate(client, AssistantService)
      return problem && agentProblemText(problem)
    },
  })
  const list = useRef<HTMLUListElement>(null)
  const conversations = data?.conversations
  // 焦点所在的那一行刚被删掉：留在列表里，方向键接着能用。
  useEffect(() => {
    if (document.activeElement === document.body) list.current?.focus()
  }, [conversations])

  if (!conversations) return error ? <ErrorState title={t('对话历史没有读出来')} error={error} onRetry={() => void refetch()} className="py-6" /> : <LoadingState className="py-8" />
  if (conversations.length === 0 && query === '' && typed === '') return <p className="px-2 py-6 text-center text-callout text-muted-foreground">{t('还没有对话')}</p>
  const renameError = rename.error ? t('操作没有完成，请重试。') : rename.data
  return (
    <>
      <SearchField label={t('搜索对话')} value={typed} onValueChange={setTyped} onSubmit={(value) => setQuery(value.trim())} className="mb-1.5 h-8 shrink-0" />
      {renameError ? <InlineError error={renameError} className="mb-1.5 px-2" /> : null}
      {conversations.length === 0 ? <p className="px-2 py-6 text-center text-callout wrap-anywhere text-muted-foreground">{t('没有找到「{0}」', query)}</p> : null}
      <ul ref={list} tabIndex={-1} className="flex min-h-0 flex-col overflow-y-auto focus-visible:outline-none">
        {conversations.map((conversation) => (
          <HistoryRow
            key={keyOf(conversation)}
            conversation={conversation}
            isCurrent={current !== undefined && keyOf(conversation) === keyOf(current)}
            isRenaming={renaming === keyOf(conversation)}
            onSelect={() => onSelect(conversation)}
            onRename={() => {
              rename.reset()
              setRenaming(keyOf(conversation))
            }}
            onRenamed={(title) => {
              setRenaming(undefined)
              if (title !== '' && title !== conversation.title) rename.mutate({ id: conversation.id, title })
            }}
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
  isRenaming: boolean
  onSelect: () => void
  onRename: () => void
  /** 没有改时给出原来的名称。 */
  onRenamed: (title: string) => void
  onRemove: () => void
}

function HistoryRow({ conversation: { title, match, updateTime, running, archived }, isCurrent, isRenaming, onSelect, onRename, onRenamed, onRemove }: HistoryRowProps) {
  const updated = toDate(updateTime)
  if (isRenaming) {
    return (
      <li className="flex px-1 py-0.5">
        <RenameField title={title} onDone={onRenamed} />
      </li>
    )
  }
  return (
    <li className={cn('group/row relative flex items-center rounded-control focus-within:bg-accent hover:bg-accent', isCurrent && 'bg-selected hover:bg-selected')}>
      {/* 焦点在哪一行由整行的底色表示，和菜单一样。 */}
      <button
        type="button"
        data-session
        title={title}
        className="flex min-w-0 flex-1 items-baseline gap-3 px-2 py-1.5 text-left focus-visible:outline-none"
        aria-current={isCurrent || undefined}
        onClick={onSelect}
        onKeyDown={(event) => {
          // macOS 上缺省时 Tab 走不到按钮：在这一行按删除键也可以，同样先确认。F2 改名。
          if (event.key === 'F2' && !archived) onRename()
          else if ((event.key === 'Backspace' || event.key === 'Delete') && !running) onRemove()
          else return
          event.preventDefault()
        }}
      >
        <span className="min-w-0 flex-1">
          <span className="block truncate text-callout">{title}</span>
          {match ? <span className="line-clamp-2 text-sub wrap-anywhere text-muted-foreground">{match}</span> : null}
        </span>
        {running ? (
          <Spinner className="icon-12 shrink-0 self-center" aria-label={t('正在执行')} />
        ) : updated ? (
          <span className="min-w-11 shrink-0 text-right text-caption text-faint-foreground tabular-nums group-focus-within/row:invisible group-hover/row:invisible">
            {formatRelative(updated, undefined, true)}
          </span>
        ) : null}
      </button>
      {/* 正在执行的不能删；以前的内置助手留下的不能改名。 */}
      {running ? null : (
        <div className="absolute right-1 flex opacity-0 group-focus-within/row:opacity-100 group-hover/row:opacity-100 pointer-coarse:opacity-100">
          {archived ? null : <RowButton icon={Pencil} name={t('改名')} label={t('给「{0}」改名', title)} onClick={onRename} />}
          <RowButton icon={Trash2} name={t('删除')} label={t('删除「{0}」', title)} onClick={onRemove} />
        </div>
      )}
    </li>
  )
}

function RowButton({ icon: Icon, name, label, onClick }: { icon: LucideIcon; name: string; label: string; onClick: () => void }) {
  return (
    <Button variant="ghost" size="icon-small" className="rounded-control text-muted-foreground" aria-label={label} title={name} onClick={onClick}>
      <Icon className="icon-12" aria-hidden />
    </Button>
  )
}

/** 回车或点到别处就改好了，Esc 放弃。 */
function RenameField({ title, onDone }: { title: string; onDone: (title: string) => void }) {
  const [value, setValue] = useState(title)
  const isDone = useRef(false)
  const finish = (name: string) => {
    // 输入框消失时还会再失去一次焦点。
    if (isDone.current) return
    isDone.current = true
    onDone(name.trim())
  }
  return (
    <Input
      data-renaming
      aria-label={t('对话的名称')}
      autoFocus
      maxLength={60}
      value={value}
      onFocus={(event) => event.currentTarget.select()}
      onChange={(event) => setValue(event.target.value)}
      onBlur={() => finish(value)}
      onKeyDown={(event) => {
        if (isComposing(event.nativeEvent)) return
        if (event.key === 'Enter') finish(value)
        else if (event.key === 'Escape') finish(title)
        else return
        event.preventDefault()
      }}
    />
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
