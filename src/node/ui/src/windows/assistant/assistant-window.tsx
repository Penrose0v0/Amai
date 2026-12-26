/**
 * 助手面板的内容：看着什么、对话（或还没有开始时的建议）、输入行。
 *
 * 窗口本身（浮在别的应用上面、失去焦点收起、拖动、快捷键）归外壳。屏幕由 Node 读取并检查：这里只知道看着哪个应用，拿不到内容。
 */
import { useQueryClient } from '@tanstack/react-query'
import { useEffect, useRef, useState } from 'react'
import { ErrorState, LoadingState } from '@/components/states'
import { SettingsService } from '@/gen/amai/v1/settings_pb'
import { useCommandKey } from '@/lib/list-navigation'
import { t } from '@/lib/i18n'
import { invalidate } from '@/lib/rpc'
import { useAvailability } from './availability'
import { Composer } from './composer'
import { Conversation, isAnswering, useConversation } from './conversation'
import { Header } from './header'
import { HistoryMenu } from './history'
import { useEscape, useKeyboardStaysIn } from './keyboard'
import { Messages } from './messages'
import { closePanel, usePanel } from './panel'
import { SelectionActions, Welcome } from './suggestions'
import { Unavailable, UnavailableNotice } from './unavailable'

export function AssistantWindow() {
  const client = useQueryClient()
  const [conversation] = useState(() => new Conversation())
  const state = useConversation(conversation)
  const { availability, model } = useAvailability()
  const [draft, setDraft] = useState('')
  const [isHistoryOpen, setHistoryOpen] = useState(false)
  const input = useRef<HTMLTextAreaElement>(null)
  const focusInput = () => input.current?.focus()

  const { panel, setOptions } = usePanel((summoned, page) => {
    setHistoryOpen(false)
    // 页面不是一直都在时，之前的对话要接回来。应用启动之后第一次唤出的除外：那是上次运行时的对话。
    if (page === 'reloaded' || (page === 'loaded' && !summoned.startNewSession && summoned.shownCount > 1n)) {
      void conversation.restore()
    } else if (summoned.startNewSession) {
      // 还没有开始的对话里写到一半的问题留着。
      if (conversation.snapshot().turns.length > 0) setDraft('')
      conversation.reset()
    } else {
      void conversation.verify()
    }
    // 密钥、登录的变化没有变更通知：每次唤出都重新看一遍助手能不能用。
    void invalidate(client, SettingsService)
    focusInput()
  })

  const answering = isAnswering(state)
  const usable = availability.state === 'ready' || availability.state === 'unknown'
  const canAsk = usable && !answering && !state.loading && state.loadError === undefined
  const attachScreen = panel?.attachScreen ?? false
  const focus = panel?.focus

  const ask = (question: string, usesMemory = true) => conversation.ask(question, { usesMemory, attachScreen })
  const startNew = () => {
    conversation.reset()
    setDraft('')
    setHistoryOpen(false)
    focusInput()
  }

  // 面板唤出、换了窗口或选中的文字、换了一段对话、上一轮结束：为下一个问题做准备。提问时只差问题本身，回答来得更快。
  const isVisible = panel?.visible ?? false
  const isReady = availability.state === 'ready'
  useEffect(() => {
    if (isVisible && isReady && !answering) void conversation.prepare()
  }, [conversation, isVisible, isReady, answering, state.id, panel?.shownCount, focus?.revision, model?.label])

  // 连上之后，刚才没有读出来的那一段自己再读一次。
  useEffect(() => {
    if (isReady && conversation.snapshot().loadError !== undefined) void conversation.open(conversation.snapshot().id)
  }, [conversation, isReady])

  // 没有回答时重新看一遍助手的状态：模型的密钥失效、额度用完，具体的原因在那里。
  const failure = state.turns.at(-1)?.error
  useEffect(() => {
    if (failure !== undefined) void invalidate(client, SettingsService)
  }, [client, failure])

  // 固定在屏幕上时，对话可能在设置里被删掉。
  useEffect(() => {
    const verify = () => void conversation.verify()
    window.addEventListener('focus', verify)
    return () => window.removeEventListener('focus', verify)
  }, [conversation])

  useEscape(closePanel)
  useCommandKey('n', startNew)
  useKeyboardStaysIn(input)

  const content = () => {
    if (state.loading) return <LoadingState className="flex-1" />
    if (state.loadError !== undefined) {
      return <ErrorState title={t('这段对话没有读出来')} error={state.loadError} onRetry={() => void conversation.open(state.id)} className="flex-1 justify-center py-6" />
    }
    if (state.turns.length > 0) {
      return (
        <>
          <Messages key={state.id} conversation={conversation} state={state} attachScreen={attachScreen} onRemoved={() => setTimeout(focusInput)} />
          {usable ? null : <UnavailableNotice availability={availability} />}
          {usable && focus?.hasSelection ? <SelectionActions disabled={!canAsk} onAsk={ask} /> : null}
        </>
      )
    }
    if (!usable) return <Unavailable availability={availability} />
    // 设置还没有读到时先空着，不闪一下建议又换成"先选一个模型"。
    return isReady ? <Welcome focus={focus} onAsk={ask} /> : <div className="flex-1" />
  }

  return (
    <div className="flex h-full flex-col">
      <Header
        panel={panel}
        context={state.context}
        model={model}
        history={
          <HistoryMenu
            open={isHistoryOpen}
            onOpenChange={setHistoryOpen}
            current={state.id}
            onSelect={(id) => {
              setHistoryOpen(false)
              void conversation.open(id)
            }}
            onRemoved={(id) => {
              if (id === state.id) startNew()
            }}
            onClosed={focusInput}
          />
        }
        onNew={startNew}
        onPinnedChange={(pinned) => setOptions({ pinned })}
      />
      <main className="flex min-h-0 flex-1 flex-col">{content()}</main>
      <Composer
        ref={input}
        draft={draft}
        onDraftChange={setDraft}
        canSend={canAsk && draft.trim() !== ''}
        onSend={() => {
          ask(draft)
          setDraft('')
        }}
        answering={answering}
        onStop={() => conversation.stop()}
        attachScreen={attachScreen}
        onAttachScreenChange={(attach) => setOptions({ attachScreen: attach })}
      />
    </div>
  )
}
