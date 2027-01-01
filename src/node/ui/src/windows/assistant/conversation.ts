/**
 * 面板里的这段对话，以及提问。
 *
 * 对话怎样进行（发送、执行、断线之后接上）都在 Node 里，回答从 WatchConversation 来：这里只留着最近一次给出的样子，不另存一份。
 */
import type { MessageInitShape } from '@bufbuild/protobuf'
import { useRef, useState } from 'react'
import type { AgentProblem } from '@/gen/amai/node/v1/agent_pb'
import { AskOutcome, AssistantService, type ChooseAnsweringRequestSchema, type Conversation, type Exchange, ExchangeStatus } from '@/gen/amai/node/v1/assistant_pb'
import { agentProblemText } from '@/lib/agent'
import { t } from '@/lib/i18n'
import { call } from '@/lib/rpc'
import { useWatch } from '@/lib/streams'
import { type Draft, handOver } from './attachments'

/** 还没有收到第一条时为 undefined。 */
export function useConversation(): Conversation | undefined {
  const [conversation, setConversation] = useState<Conversation>()
  useWatch(AssistantService.method.watchConversation, {}, ({ update }) => {
    if (update.case === 'conversation') setConversation(update.value)
    else if (update.case === 'exchange') setConversation((shown) => shown && replaceExchange(shown, update.value))
  })
  return conversation
}

/** 其余的一问一答保持原来的对象：回答每长一点只有它自己重画。 */
function replaceExchange(conversation: Conversation, changed: Exchange): Conversation {
  return { ...conversation, exchanges: conversation.exchanges.map((exchange) => (exchange.id === changed.id ? changed : exchange)) }
}

export const isRunning = ({ status }: Exchange) => status === ExchangeStatus.SENDING || status === ExchangeStatus.RUNNING || status === ExchangeStatus.WAITING

/** 能对这段对话做的事。没有做成的原因在 `notice`，由面板顶上的一条显示。 */
export function useActions(conversation: Conversation | undefined) {
  const [notice, setNotice] = useState<string>()
  // 刚发出、Agent 还没有收下：这期间不会再发一遍。
  const [asked, setAsked] = useState<object>()
  // 还在把文件交给 Node，没有开始问：这时的停止由这里做到。
  const handingOver = useRef<AbortController>(undefined)
  const isSending = asked !== undefined || (conversation?.exchanges.some(({ status }) => status === ExchangeStatus.SENDING) ?? false)

  /** 没有得到 Node 的答复与没有做成一样说。 */
  const attempt = async (action: () => Promise<{ problem?: AgentProblem | undefined }>) => {
    try {
      const { problem } = await action()
      if (problem) setNotice(agentProblemText(problem))
    } catch {
      setNotice(failed())
    }
  }

  /** 返回 Agent 收下了没有。 */
  const send = async (request: () => Promise<{ outcome: AskOutcome; problem?: AgentProblem | undefined }>): Promise<boolean> => {
    const mine = {}
    setNotice(undefined)
    setAsked(mine)
    let reason: string | undefined
    try {
      const { outcome, problem } = await request()
      if (outcome === AskOutcome.STARTED) return true
      reason = whyNotSent(outcome, problem)
    } catch {
      reason = failed()
    } finally {
      // 这期间可能已经换了一段对话，又问了别的。
      setAsked((asked) => (asked === mine ? undefined : asked))
    }
    setNotice(reason)
    return false
  }

  return {
    /** 有回答正在生成，或者正在发送。 */
    isBusy: isSending || (conversation?.busy ?? false),
    isSending,
    notice,
    setNotice,
    /** 正在回答时加进那一轮。`replaceLast`：换掉最后一问。 */
    ask: ({ text, files }: Draft, replaceLast = false) =>
      send(async () => {
        handingOver.current = new AbortController()
        const { signal } = handingOver.current
        const { ids, problem } = await handOver(files, signal)
        if (signal.aborted) return { outcome: AskOutcome.CANCELED }
        if (problem) return { outcome: AskOutcome.FAILED, problem }
        return call(AssistantService.method.ask, { question: text.trim(), files: ids, replaceLast })
      }),
    regenerate: () => void send(() => call(AssistantService.method.regenerate, {})),
    stop: () => {
      handingOver.current?.abort()
      void attempt(() => call(AssistantService.method.stop, {}))
    },
    choose: (choice: MessageInitShape<typeof ChooseAnsweringRequestSchema>) => {
      setNotice(undefined)
      void attempt(() => call(AssistantService.method.chooseAnswering, choice))
    },
    startNew: () => {
      setNotice(undefined)
      setAsked(undefined)
      void attempt(async () => {
        await call(AssistantService.method.startConversation, {})
        return {}
      })
    },
    open: (id: string, archived: boolean) => {
      setNotice(undefined)
      setAsked(undefined)
      void attempt(() => call(AssistantService.method.openConversation, { id, archived }))
    },
  }
}

const failed = () => t('操作没有完成，请重试。')

/** 用户自己撤回的不用说明。 */
function whyNotSent(outcome: AskOutcome, problem: AgentProblem | undefined): string | undefined {
  switch (outcome) {
    case AskOutcome.CANCELED:
      return undefined
    case AskOutcome.WITHHELD:
      return t('这句话含有密码、验证码一类的字样，没有发出。请换个说法，或在设置里关闭「检查我输入的内容」。')
    default:
      return problem ? agentProblemText(problem) : failed()
  }
}
