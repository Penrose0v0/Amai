import { AppWindow, ArrowUp, Plus, Square, X } from 'lucide-react'
import { type ClipboardEvent, type KeyboardEvent, type Ref, useRef } from 'react'
import { Button } from '@/components/ui/button'
import { Tooltip } from '@/components/ui/feedback'
import { t } from '@/lib/i18n'
import { hasCommandModifier, isComposing } from '@/lib/platform'
import { cn } from '@/lib/utils'
import { type Draft, isEmpty, pastedFiles } from './attachments'
import { DraftFiles } from './files'
import { dragsPanel } from './panel'

interface ComposerProps {
  ref: Ref<HTMLTextAreaElement>
  /** 所在的对话：换掉最后一问时，原来的图片从那里取。 */
  session: string
  draft: Draft
  onDraftChange: (draft: Draft) => void
  onAttach: (files: File[]) => void
  /** 正在改最后一问，不是问新的。 */
  editing: boolean
  onCancelEditing: () => void
  /** 现在发送会不会被接受。不接受时按回车也不做什么，写好的内容留着。 */
  canSend: boolean
  onSend: () => void
  answering: boolean
  onStop: () => void
  attachScreen: boolean
  onAttachScreenChange: (attach: boolean) => void
}

/** 输入框两边的按钮：与只有一行时的输入框一样高。 */
const ROUND = 'size-[34px] rounded-full px-0 windows:rounded-toolbar'

/** 面板的下沿：要不要带上屏幕、要发送的文件、输入框、发送或停止。 */
export function Composer({ ref, session, draft, onDraftChange, onAttach, editing, onCancelEditing, canSend, onSend, answering, onStop, attachScreen, onAttachScreenChange }: ComposerProps) {
  const picker = useRef<HTMLInputElement>(null)
  const sendOnEnter = (event: KeyboardEvent<HTMLTextAreaElement>) => {
    if (event.key !== 'Enter' || event.shiftKey || event.altKey) return
    // 输入法里的回车是确定正在写的词，不是发送。
    if (isComposing(event.nativeEvent)) return
    // 单独的回车，或 ⌘ / Ctrl 加回车；其他组合交给输入框自己处理。
    if ((event.metaKey || event.ctrlKey) && !hasCommandModifier(event)) return
    event.preventDefault()
    if (canSend) onSend()
  }
  const paste = (event: ClipboardEvent) => {
    const files = pastedFiles(event.clipboardData)
    if (files.length === 0) return
    event.preventDefault()
    onAttach(files)
  }

  return (
    <div {...dragsPanel()} className="flex shrink-0 flex-col gap-2 px-3.5 pt-2 pb-3.5">
      {editing ? (
        <div role="status" className="flex items-center gap-2 text-sub text-muted-foreground">
          {t('正在修改上一个问题，发送后重新回答。')}
          <Button variant="ghost" size="icon-small" aria-label={t('不改了')} title={t('不改了')} onClick={onCancelEditing}>
            <X className="icon-12" aria-hidden />
          </Button>
        </div>
      ) : null}
      <DraftFiles session={session} files={draft.files} onRemove={(id) => onDraftChange({ ...draft, files: draft.files.filter((file) => file.id !== id) })} />
      <div className="flex items-end gap-2">
        <Tooltip side="top" content={attachScreen ? t('已开启：每条消息都会带上当前窗口的截图（发出前遮住密码、密钥等内容）。点击关闭。') : t('开启后，每条消息都会带上当前窗口的截图')}>
          <Button
            variant={attachScreen ? 'primary' : 'secondary'}
            className={ROUND}
            aria-label={t('带上屏幕')}
            aria-pressed={attachScreen}
            onClick={() => onAttachScreenChange(!attachScreen)}
          >
            <AppWindow className="icon-15" aria-hidden />
          </Button>
        </Tooltip>
        <Tooltip side="top" content={t('添加图片或文件，也可以直接拖进来或粘贴')}>
          <Button className={ROUND} aria-label={t('添加图片或文件')} onClick={() => picker.current?.click()}>
            <Plus className="icon-16" aria-hidden />
          </Button>
        </Tooltip>
        <input
          ref={picker}
          type="file"
          multiple
          hidden
          data-testid="file-picker"
          onChange={({ currentTarget }) => {
            onAttach([...(currentTarget.files ?? [])])
            // 拿掉之后再选同一个，也要有变化的事件。
            currentTarget.value = ''
          }}
        />
        <div className="grid min-w-0 flex-1 rounded-[17px] bg-secondary px-4 py-2 text-body windows:rounded-toolbar windows:py-[7px]">
          {/* 与输入框同样排版的一份，撑出要用的高度：输入框自己不会随内容变高。超过六行之后在里面滚动。 */}
          <div className="invisible col-start-1 row-start-1 max-h-[6lh] overflow-hidden wrap-anywhere whitespace-pre-wrap" aria-hidden>
            {draft.text}{' '}
          </div>
          <textarea
            ref={ref}
            rows={1}
            autoFocus
            // 问题里常有人名、项目名，几种语言混着写：不画一片红线。
            spellCheck={false}
            className="col-start-1 row-start-1 h-full min-h-0 w-full resize-none overflow-y-auto bg-transparent wrap-anywhere focus-visible:outline-none"
            aria-label={t('问点什么…')}
            placeholder={answering ? t('接着说…') : t('问点什么…')}
            value={draft.text}
            onChange={(event) => onDraftChange({ ...draft, text: event.target.value })}
            onKeyDown={sendOnEnter}
            onPaste={paste}
          />
        </div>
        {answering ? (
          <Tooltip side="top" content={t('停止')}>
            <Button className={ROUND} aria-label={t('停止')} onClick={onStop}>
              <Square className="icon-12 fill-current" aria-hidden />
            </Button>
          </Tooltip>
        ) : null}
        {/* 正在回答时先是停止；写了什么才能接着发。 */}
        {answering && isEmpty(draft) ? null : (
          <Tooltip side="top" content={t('发送 (⌘↩)')}>
            <Button
              variant={canSend ? 'primary' : 'secondary'}
              className={cn(ROUND, !canSend && 'text-muted-foreground')}
              aria-label={t('发送 (⌘↩)')}
              aria-disabled={!canSend}
              onClick={() => (canSend ? onSend() : undefined)}
            >
              <ArrowUp className="icon-16" strokeWidth={2.4} aria-hidden />
            </Button>
          </Tooltip>
        )}
      </div>
    </div>
  )
}

/** 以前的内置助手留下的对话不能接着问：Agent 没有它的上下文。 */
export function ArchiveFooter({ onNew }: { onNew: () => void }) {
  return (
    <div {...dragsPanel()} className="flex shrink-0 items-center gap-3 px-4 pt-2 pb-3.5">
      <p className="min-w-0 text-sub text-muted-foreground">{t('这是以前的内置助手留下的对话，只能查看。')}</p>
      <Button size="medium" className="ml-auto" autoFocus onClick={onNew}>
        {t('新建对话')}
      </Button>
    </div>
  )
}
