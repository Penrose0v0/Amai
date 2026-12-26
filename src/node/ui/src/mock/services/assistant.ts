/**
 * 助手的两个服务：界面经 Node 提问（它读屏幕），直接向 Hub 读写对话记录。
 * 行为以 src/node/core/src/node/assistant.rs 与 src/hub/internal/{assistant,assistantrpc} 为准。
 */
import type { MessageInitShape } from '@bufbuild/protobuf'
import { Code, ConnectError, type ServiceImpl } from '@connectrpc/connect'
import type { AskRequest, AskResponseSchema, AssistantService as NodeAssistantService } from '@/gen/amai/node/v1/assistant_pb'
import type { AssistantService, TurnContextSummarySchema } from '@/gen/amai/v1/assistant_pb'
import { HUB_UNREACHABLE } from '@/lib/errors'
import { type RecordedConversation, type Reply, type ReplyFailure, titleOf } from '../assistant'
import { stamp } from '../records'
import { answerTo } from '../seed/assistant'
import type { MockWorld } from '../world'
import { pause } from './hub'

const FAILURES: Record<Exclude<ReplyFailure, 'cut off'>, readonly [Code, string]> = {
  unreachable: [Code.Unavailable, HUB_UNREACHABLE],
  'not configured': [Code.Unavailable, 'the assistant is not available'],
  model: [Code.Unavailable, 'the model is not available'],
  busy: [Code.FailedPrecondition, 'the previous turn has not finished'],
  unpaired: [Code.Unauthenticated, 'this device is not paired'],
}

const failure = (how: Exclude<ReplyFailure, 'cut off'>) => new ConnectError(FAILURES[how][1], FAILURES[how][0])

/** 到了安排好出错的那一步：抛出错误；断开时返回 true，由调用处直接结束。 */
function failsAt(stage: 'start' | 'context' | 'middle', { fails }: Reply): boolean {
  if (fails?.at !== stage) return false
  if (fails.how === 'cut off') return true
  throw failure(fails.how)
}

type Event = MessageInitShape<typeof AskResponseSchema>

export function assistantServices(world: MockWorld) {
  const { assistant, store } = world
  const { conversations } = assistant
  /** 正在回答的会话，以及停止之后还没收尾的。 */
  const busy = new Set<string>()
  /** 开始一轮，返回结束它的函数。对面停止读取之后，这里的生成器不一定还会继续，所以取消另外监听。 */
  const begin = (sessionId: string, signal: AbortSignal) => {
    const stopped = () => setTimeout(() => busy.delete(sessionId), assistant.windsDownFor)
    busy.add(sessionId)
    signal.addEventListener('abort', stopped, { once: true })
    return () => {
      if (signal.aborted) return
      signal.removeEventListener('abort', stopped)
      busy.delete(sessionId)
    }
  }

  const summary = (includesScreenshot = false, sources = 0): MessageInitShape<typeof TurnContextSummarySchema> => {
    const { appName = '', windowTitle = '', hasSelection = false } = assistant.panel.value.focus ?? {}
    const { blockedReason } = assistant
    return {
      ...(appName ? { appName, windowTitle } : {}),
      hasSelection,
      includesScreenText: blockedReason === undefined,
      includesScreenshot,
      recentStateCount: 3,
      memorySourceCount: sources,
      ...(blockedReason === undefined ? {} : { blockedReason }),
    }
  }

  const find = (id: string): RecordedConversation => {
    const found = conversations.get(id) ?? { title: '', updatedAt: Date.now(), messages: [] }
    conversations.set(id, found)
    return found
  }

  async function* answer(reply: Reply, question: string, { sessionId, includeMemory, attachScreen }: AskRequest, finished: () => void, signal: AbortSignal): AsyncGenerator<Event> {
    const { pace } = assistant
    const typical = answerTo(question, { locale: world.options.locale, now: world.options.now, usesMemory: includeMemory })
    const { text = typical.text, sources = reply.text === undefined ? typical.sources : [] } = reply

    if (reply.holdAt === -1) await assistant.hold(signal)
    await pause(pace.searching, signal)
    yield { event: { event: { case: 'context', value: summary(attachScreen, sources.length) } } }
    if (failsAt('context', reply)) return
    await pause(pace.thinking, signal)

    const characters = [...text]
    const stops = [...new Set([reply.holdAt ?? 0, Math.floor(characters.length / 2), characters.length])].filter((at) => at >= 0).sort((a, b) => a - b)
    let shown = 0
    for (const stop of stops) {
      while (shown < stop) {
        const part = characters.slice(shown, Math.min(shown + 6, stop)).join('')
        shown = Math.min(shown + 6, stop)
        yield { event: { event: { case: 'textDelta', value: part } } }
        await pause(pace.writing, signal)
      }
      if (shown === reply.holdAt) await assistant.hold(signal)
      if (shown >= Math.floor(characters.length / 2) && failsAt('middle', reply)) return
    }
    signal.throwIfAborted()

    const conversation = find(sessionId)
    // 空的回答不写进记录。
    const id = text === '' ? '' : store.nextId('message')
    if (id) conversation.messages.push({ id, role: 'assistant', text, at: Date.now(), sources })
    conversation.updatedAt = Date.now()
    finished()
    yield { event: { event: { case: 'finished', value: { text: text.trim(), sources: [...sources], messageId: id } } } }
  }

  const nodeAssistantService: ServiceImpl<typeof NodeAssistantService> = {
    async prepareTurn({ sessionId }) {
      assistant.prepared.push(sessionId)
      if (!world.reachable) throw failure('unreachable')
      return { summary: busy.has(sessionId) ? {} : summary() }
    },
    async *ask(request, { signal }) {
      const { sessionId, regenerate } = request
      assistant.asked.push(request)
      if (!world.reachable) throw failure('unreachable')
      if (assistant.problem) throw failure('not configured')
      if (busy.has(sessionId)) throw failure('busy')
      if (regenerate && conversations.get(sessionId)?.messages.at(-1)?.role !== 'assistant') throw new ConnectError('nothing to regenerate', Code.FailedPrecondition)
      if (!regenerate && request.question.trim() === '') throw new ConnectError('the question is empty', Code.InvalidArgument)
      const reply = assistant.takeReply()
      if (failsAt('start', reply)) return

      const conversation = find(sessionId)
      if (regenerate) conversation.messages.pop()
      const question = regenerate ? (conversation.messages.findLast((message) => message.role === 'user')?.text ?? '') : request.question.trim()
      if (!regenerate) {
        conversation.title ||= titleOf(question)
        conversation.messages.push({ id: store.nextId('message'), role: 'user', text: question, at: Date.now(), sources: [] })
        conversation.updatedAt = Date.now()
      }
      const finished = begin(sessionId, signal)
      try {
        yield* answer(reply, question, { ...request, attachScreen: request.attachScreen && !regenerate }, finished, signal)
      } finally {
        finished()
      }
    },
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
    openAssistantSettings() {
      assistant.settingsOpened += 1
      return {}
    },
  }

  const assistantService: Partial<ServiceImpl<typeof AssistantService>> = {
    listAssistantSessions: ({ limit }) => ({
      sessions: [...conversations]
        .sort(([, a], [, b]) => b.updatedAt - a.updatedAt)
        .slice(0, limit || 50)
        .map(([id, { title, updatedAt }]) => ({ id, title, updateTime: stamp(updatedAt) })),
    }),
    // 不认识的标识是空的记录，不是错误：新的对话在第一次提问之前就是这样。
    getAssistantTranscript: ({ sessionId }) => ({
      messages: (conversations.get(sessionId)?.messages ?? []).map(({ id, role, text, at, sources }) => ({ id, role, text, sources: [...sources], createTime: stamp(at) })),
    }),
    deleteAssistantSession({ sessionId }) {
      if (sessionId === '') conversations.clear()
      else conversations.delete(sessionId)
      return {}
    },
    deleteAssistantMessage({ messageId }) {
      for (const conversation of conversations.values()) {
        const index = conversation.messages.findIndex((message) => message.id === messageId)
        if (index < 0) continue
        conversation.messages.splice(index, 1)
        return {}
      }
      throw new ConnectError('message not found', Code.NotFound)
    },
  }

  return { nodeAssistantService, assistantService }
}
