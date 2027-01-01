/**
 * 助手面板的内容：看着什么、对话（或还没有开始时的建议）、等用户批准的操作、输入行。
 *
 * 窗口本身（浮在别的应用上面、失去焦点收起、拖动、快捷键）归外壳；对话与屏幕归 Node：这里只知道看着哪个应用，拿不到屏幕内容。
 */
import { useRef, useState } from 'react'
import { LoadingState } from '@/components/states'
import { AgentStatus } from '@/gen/amai/node/v1/agent_pb'
import { useAgentState } from '@/lib/agent'
import { useCommandKey } from '@/lib/list-navigation'
import { Answering } from './answering'
import { ActiveLeases, ApprovalCards, useApprovals } from './approvals'
import { ArchiveFooter, Composer } from './composer'
import { useActions, useConversation } from './conversation'
import { Header } from './header'
import { HistoryMenu } from './history'
import { useEscape, useKeyboardStaysIn } from './keyboard'
import { Messages } from './messages'
import { ConnectionBanner, Notice, SetupNotice, SetupState } from './notices'
import { closePanel, usePanel } from './panel'
import { agentLabel, setupOf } from './setup'
import { Welcome } from './suggestions'

export function AssistantWindow() {
  const agent = useAgentState()
  const conversation = useConversation()
  const { approvals, leases } = useApprovals()
  const [draft, setDraft] = useState('')
  const { isBusy, notice, setNotice, ask, regenerate, stop, choose, startNew, open } = useActions(conversation, setDraft)
  const [isHistoryOpen, setHistoryOpen] = useState(false)
  const input = useRef<HTMLTextAreaElement>(null)
  const focusInput = () => input.current?.focus()

  const { panel, setOptions } = usePanel(() => {
    setHistoryOpen(false)
    focusInput()
  })

  const setup = setupOf(agent, conversation)
  const isArchived = conversation?.archived ?? false
  const canAsk = conversation !== undefined && !isBusy && !conversation.loading && !isArchived && setup === undefined
  const attachScreen = panel?.attachScreen ?? false

  const beginNew = () => {
    startNew()
    setHistoryOpen(false)
    focusInput()
  }

  useEscape(closePanel)
  useCommandKey('n', beginNew)
  useKeyboardStaysIn(input)

  const content = () => {
    if (conversation && conversation.exchanges.length > 0) {
      return (
        <>
          <Messages key={conversation.exchanges[0]?.id} conversation={conversation} isBusy={isBusy} isWaiting={approvals.length > 0} onRegenerate={canAsk ? regenerate : undefined} />
          {setup && !isArchived ? <SetupNotice setup={setup} agent={agent} /> : null}
        </>
      )
    }
    if (setup && !isArchived) return <SetupState setup={setup} agent={agent} />
    if (conversation?.loading) return <LoadingState className="flex-1" />
    // 状态还没有到时先空着，不闪一下建议又换成"先设置 Amai Agent"。
    return agent && conversation && !isArchived ? <Welcome focus={panel?.focus} onAsk={ask} /> : <div className="flex-1" />
  }

  return (
    <div className="flex h-full flex-col">
      <Header
        panel={panel}
        // 以前的内置助手留下的不是由 Agent 回答的。
        answeredBy={agent && setup === undefined && !isArchived ? agentLabel(agent, conversation) : undefined}
        isConnecting={agent?.status === AgentStatus.CONNECTING}
        history={
          <HistoryMenu
            open={isHistoryOpen}
            onOpenChange={setHistoryOpen}
            current={conversation}
            onSelect={({ id, archived }) => {
              setHistoryOpen(false)
              if (id !== conversation?.id || archived !== conversation.archived) open(id, archived)
            }}
            onCurrentRemoved={beginNew}
            onClosed={focusInput}
          />
        }
        onNew={beginNew}
        onPinnedChange={(pinned) => setOptions({ pinned })}
      />
      <ConnectionBanner agent={agent} />
      {notice ? <Notice text={notice} onDismiss={() => setNotice(undefined)} /> : null}
      <main className="flex min-h-0 flex-1 flex-col">{content()}</main>
      <ActiveLeases leases={leases} onError={setNotice} />
      <ApprovalCards approvals={approvals} shownAs={panel?.visible ? String(panel.shownCount) : undefined} onError={setNotice} onDecided={focusInput} />
      {isArchived ? (
        <ArchiveFooter onNew={beginNew} />
      ) : (
        <Composer
          ref={input}
          draft={draft}
          onDraftChange={setDraft}
          canSend={canAsk && draft.trim() !== ''}
          onSend={() => {
            ask(draft.trim())
            setDraft('')
          }}
          answering={isBusy}
          onStop={stop}
          attachScreen={attachScreen}
          onAttachScreenChange={(attach) => setOptions({ attachScreen: attach })}
        />
      )}
      {conversation && !isArchived && agent?.settings?.selectable ? (
        <Answering settings={agent.settings} conversation={conversation} onChoose={choose} onClosed={focusInput} />
      ) : null}
    </div>
  )
}
