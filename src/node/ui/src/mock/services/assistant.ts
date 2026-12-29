/**
 * 助手的两个服务：面板里的对话由 Node 进行（回答来自 Amai Agent），以前的内置助手留下的对话在 Hub 上。
 * 行为以契约的注释（src/proto/amai/node/v1/assistant.proto）为准。
 */
import { create, type MessageInitShape } from '@bufbuild/protobuf'
import type { ServiceImpl } from '@connectrpc/connect'
import { AgentProblemKind } from '@/gen/amai/node/v1/agent_pb'
import {
  ApprovalChoice,
  AskOutcome,
  type AssistantService as NodeAssistantService,
  type Conversation,
  type Exchange,
  ExchangeSchema,
  ExchangeStatus,
  type ListModelsResponseSchema,
  type ToolCall,
  ToolCallSchema,
  ToolStatus,
} from '@/gen/amai/node/v1/assistant_pb'
import type { AssistantService } from '@/gen/amai/v1/assistant_pb'
import { type MockConversation, type Problem, type Reply, titleOf } from '../assistant'
import { stamp } from '../records'
import { answerTo } from '../seed/assistant'
import type { MockWorld } from '../world'
import { pause } from './hub'

const BUSY: Problem = { kind: AgentProblemKind.REFUSED, code: 'busy', message: 'a turn is running' }

const MODELS: Record<string, MessageInitShape<typeof ListModelsResponseSchema>> = {
  claude: {
    defaultModel: 'default',
    models: [
      { id: 'default', name: 'Default (recommended)', description: 'Large · Best for everyday, complex tasks' },
      { id: 'large', name: 'Large', description: 'Most capable for ambitious work, at a much higher cost' },
      { id: 'small', name: 'Small', description: 'Fastest for quick answers' },
    ],
  },
  codex: {
    defaultModel: 'codex-large',
    models: [
      { id: 'codex-large', name: 'codex-large', description: 'Latest frontier agentic coding model.' },
      { id: 'codex-small', name: 'codex-small', description: '' },
    ],
  },
}

interface Outcome {
  outcome: AskOutcome
  problem?: Problem
}

export function assistantServices(world: MockWorld) {
  const { assistant, store } = world
  const { conversations } = assistant

  /** 问一个问题，等到开始执行；没有执行时对话回到原来的样子。`kept` 是保留在前面的问答。 */
  const begin = async (question: string, kept: readonly Exchange[]): Promise<Outcome> => {
    const conversation = assistant.current
    if (conversation.running) return { outcome: AskOutcome.FAILED, problem: BUSY }
    const reply = assistant.takeReply()
    if (reply.refused === 'withheld') return { outcome: AskOutcome.WITHHELD }

    const before = conversation.exchanges
    const running = new AbortController()
    let exchange = create(ExchangeSchema, { id: store.nextId('exchange'), question, status: ExchangeStatus.SENDING })
    assistant.update(conversation, { running, exchanges: [...kept, exchange] })
    const withdraw = (outcome: Outcome) => {
      assistant.update(conversation, { running: undefined, exchanges: before })
      return outcome
    }
    try {
      await pause(assistant.pace.sending, running.signal)
      if (reply.holdAt === 'sending') await assistant.hold(running.signal)
      running.signal.throwIfAborted()
    } catch {
      return withdraw({ outcome: AskOutcome.CANCELED })
    }
    if (reply.refused) return withdraw({ outcome: AskOutcome.FAILED, problem: reply.refused })

    exchange = { ...exchange, status: ExchangeStatus.RUNNING }
    conversations.add(conversation)
    assistant.update(conversation, {
      id: conversation.id || store.nextId('session'),
      title: conversation.title || titleOf(question),
      updatedAt: Date.now(),
      exchanges: [...kept, exchange],
    })
    void execute(conversation, exchange, reply, running.signal)
    return { outcome: AskOutcome.STARTED }
  }

  const execute = async (conversation: MockConversation, started: Exchange, reply: Reply, signal: AbortSignal) => {
    const { pace } = assistant
    let exchange = started
    const show = (change: Partial<Exchange>, rest: Partial<MockConversation> = {}) => {
      exchange = { ...exchange, ...change }
      assistant.update(conversation, { ...rest, exchanges: [...conversation.exchanges.slice(0, -1), exchange] })
    }
    const finish = (change: Partial<Exchange>) => show(change, { running: undefined, updatedAt: Date.now() })
    const typical = answerTo(exchange.question, world.options)
    const { text = typical.text, sources = reply.text === undefined ? typical.sources : [], tools = [], denied = [] } = reply
    try {
      for (const [index, { fails, ...tool }] of tools.entries()) {
        const step = (status: ToolStatus): ToolCall => create(ToolCallSchema, { id: `tool-${index}`, ...tool, status })
        const earlier = exchange.tools
        show({ tools: [...earlier, step(ToolStatus.RUNNING)] })
        await pause(pace.tool, signal)
        if (reply.holdAt === 'tool' && index === tools.length - 1) await assistant.hold(signal)
        signal.throwIfAborted()
        show({ tools: [...earlier, step(fails ? ToolStatus.FAILED : ToolStatus.COMPLETED)] })
      }
      if (denied.length > 0) show({ denied: [...denied] })
      await pause(pace.thinking, signal)

      const characters = [...text]
      const half = Math.floor(characters.length / 2)
      const stops = [...new Set([typeof reply.holdAt === 'number' ? reply.holdAt : 0, half, characters.length])].sort((a, b) => a - b)
      let shown = 0
      for (const stop of stops) {
        while (shown < stop) {
          shown = Math.min(shown + 6, stop)
          show({ answer: characters.slice(0, shown).join('') })
          await pause(pace.writing, signal)
        }
        if (shown === reply.holdAt) await assistant.hold(signal)
        signal.throwIfAborted()
        if (reply.fails && shown >= half) return finish({ status: ExchangeStatus.FAILED, problem: create(ExchangeSchema, { problem: reply.fails }).problem })
      }
      finish({ status: ExchangeStatus.COMPLETE, sources: create(ExchangeSchema, { sources: [...sources] }).sources })
    } catch {
      finish({ status: ExchangeStatus.INTERRUPTED })
    }
  }

  const find = (id: string, archived: boolean) => [...conversations].find((conversation) => conversation.id === id && conversation.archived === archived)

  const nodeAssistantService: ServiceImpl<typeof NodeAssistantService> = {
    async *watchPanel(_, { signal }) {
      for await (const state of assistant.panel.watch(signal)) yield { state }
    },
    setPanelOptions({ pinned, attachScreen }) {
      assistant.setOptions({ ...(pinned === undefined ? {} : { pinned }), ...(attachScreen === undefined ? {} : { attachScreen }) })
      return { state: assistant.panel.value }
    },
    closePanel() {
      assistant.hide()
      return {}
    },
    openSource({ source }) {
      if (source) assistant.openedSources.push(source)
      return {}
    },

    async *watchConversation(_, { signal }) {
      let previous: Conversation | undefined
      for await (const conversation of assistant.shown.watch(signal)) {
        const changed = previous && onlyChange(previous, conversation)
        previous = conversation
        yield { update: changed ? { case: 'exchange', value: changed } : { case: 'conversation', value: conversation } }
      }
    },
    ask({ question }) {
      assistant.asked.push(question)
      return begin(question.trim(), assistant.current.exchanges)
    },
    async regenerate(): Promise<Outcome> {
      const { exchanges } = assistant.current
      const last = exchanges.at(-1)
      if (!last) return { outcome: AskOutcome.FAILED, problem: { kind: AgentProblemKind.FAILED } }
      return begin(last.question, exchanges.slice(0, -1))
    },
    stop() {
      assistant.current.running?.abort()
      return {}
    },
    chooseAnswering({ model, permissions }) {
      const problem = world.agent.takeRefusal()
      if (problem) return { problem }
      assistant.choose({ ...(model ? { backend: model.backend, model: model.model } : {}), ...(permissions === undefined ? {} : { permissions }) })
      return {}
    },
    async listModels({ backend }, { signal }) {
      await pause(world.options.delay, signal)
      const problem = world.agent.takeRefusal()
      return problem ? { problem } : (MODELS[backend] ?? {})
    },
    startConversation() {
      assistant.show()
      return {}
    },
    async openConversation({ id, archived }, { signal }) {
      const conversation = find(id, archived)
      if (!conversation) return { problem: { kind: AgentProblemKind.REFUSED, code: 'not_found', message: 'session not found' } }
      assistant.show({ id, archived, title: conversation.title, updatedAt: conversation.updatedAt, loading: true, exchanges: [] })
      await pause(world.options.delay, signal)
      if (assistant.current.id === id) assistant.show(conversation)
      return {}
    },
    // 连不上的一边只是缺这一边。
    listConversations: () => ({
      conversations: [...conversations]
        .filter(({ archived }) => !archived || world.reachable)
        .sort((a, b) => b.updatedAt - a.updatedAt)
        .map(({ id, archived, title, updatedAt, running }) => ({ id, archived, title, updateTime: stamp(updatedAt), running: running !== undefined })),
    }),
    deleteConversation({ id, archived }) {
      const conversation = find(id, archived)
      if (conversation?.running) return { problem: BUSY }
      if (conversation) conversations.delete(conversation)
      return {}
    },
    deleteAllConversations() {
      for (const conversation of [...conversations]) if (!conversation.running) conversations.delete(conversation)
      assistant.show()
      return { left: conversations.size }
    },

    async *watchApprovals(_, { signal }) {
      yield* assistant.approvals.watch(signal)
    },
    decideApproval({ id, choice }) {
      assistant.decisions.push({ id, choice })
      const { approvals } = assistant.approvals.value
      const source = approvals.find((approval) => approval.id === id)?.source
      if (choice === ApprovalChoice.LONGER && source?.case === 'device') {
        const { principal, deviceId, deviceName, capability, leaseSeconds } = source.value
        assistant.lease({ principal, deviceId, deviceName, capability, expireTime: stamp(Date.now() + leaseSeconds * 1000) })
      }
      assistant.settle(id)
      return {}
    },
    stopLease(request) {
      assistant.stoppedLeases.push(request)
      const leases = assistant.approvals.value.leases.filter(
        ({ principal, deviceId, capability }) => principal !== request.principal || deviceId !== request.deviceId || capability !== request.capability,
      )
      assistant.approvals.set({ ...assistant.approvals.value, leases })
      return {}
    },
  }

  /** 界面只经 Node 查看与删除（上面的服务）；这里留着 Hub 自己的列表与删除。 */
  const archive = () => [...conversations].filter(({ archived }) => archived)
  const assistantService: Partial<ServiceImpl<typeof AssistantService>> = {
    listAssistantSessions: () => ({ sessions: archive().map(({ id, title, updatedAt }) => ({ id, title, updateTime: stamp(updatedAt) })) }),
    deleteAssistantSession({ sessionId }) {
      for (const conversation of archive()) if (sessionId === '' || conversation.id === sessionId) conversations.delete(conversation)
      return {}
    },
  }

  return { nodeAssistantService, assistantService }
}

/** 只有一问一答变了时给出它，与 Node 一样只发这一个。 */
function onlyChange(before: Conversation, after: Conversation): Exchange | undefined {
  if (before.backend !== after.backend || before.model !== after.model || before.permissions !== after.permissions) return undefined
  if (before.id !== after.id || before.archived !== after.archived || before.loading !== after.loading || before.busy !== after.busy) return undefined
  if (before.exchanges.length !== after.exchanges.length) return undefined
  const changed = after.exchanges.filter((exchange, index) => exchange !== before.exchanges[index])
  return changed.length === 1 && before.exchanges.some(({ id }) => id === changed[0]!.id) ? changed[0] : undefined
}
