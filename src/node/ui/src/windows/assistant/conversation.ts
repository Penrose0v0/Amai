/**
 * 正在看的一段对话：提问与流式的回答、停止、重试、重新生成、打开历史里的一段、删除其中一条。
 *
 * 不放进查询缓存：回答是一段一段来的，而缓存在断线恢复之后会整体重读，正在显示的回答就没有了。对话记录以 Hub 上的为准，
 * 这里只有正在看的这一份，加上不进记录的部分（中途停下的回答、出错的原因）。
 */
import { Code, ConnectError } from '@connectrpc/connect'
import { useSyncExternalStore } from 'react'
import { AssistantService as NodeAssistantService, type AskRequest } from '@/gen/amai/node/v1/assistant_pb'
import { type AskResponse, type AssistantMemorySource, type AssistantMessage, AssistantService, type TurnContextSummary } from '@/gen/amai/v1/assistant_pb'
import { isNotFound } from '@/lib/errors'
import { call, stream } from '@/lib/rpc'

export interface Answer {
  text: string
  sources: readonly AssistantMemorySource[]
  /** 在对话记录里的标识。只有完整结束、不为空的回答写进记录，其余为空。 */
  record: string
}

/**
 * - searching：已经发出，Hub 在检索记忆；
 * - writing：上下文已经给出，模型在写；
 * - answered：完整结束。回答的文字可能是空的；
 * - stopped：用户停下的，已经显示的部分留着；
 * - unanswered：没有回答：出错了，或者记录里就只有问题。
 */
export type TurnStatus = 'searching' | 'writing' | 'answered' | 'stopped' | 'unanswered'

/** 一个问题和它的回答。 */
export interface Turn {
  key: string
  /** 只剩回答、问题已经删掉时为空。 */
  question: string
  /** 翻译、润色只处理选中的文字，不检索记忆。 */
  usesMemory: boolean
  /** 问题已经写进对话记录。没有送到 Hub 的不在里面。 */
  recorded: boolean
  status: TurnStatus
  answer?: Answer | undefined
  /** 最近一次提问或重新生成为什么没有成功。 */
  error?: unknown
}

export interface ConversationState {
  id: string
  turns: readonly Turn[]
  /** 正在读历史里的一段。 */
  loading: boolean
  /** 历史里的这一段没有读出来。 */
  loadError?: unknown
  /** 最近一次准备或提问时，屏幕上的哪些内容交给了 Hub。 */
  context?: TurnContextSummary | undefined
}

/** 正在进行的一轮。 */
interface Running {
  key: string
  reading: AbortController
  /** 已经收到的文字，可能比显示出来的多一点。 */
  text: string
  /** Hub 已经给出上下文：重新生成时，原来的回答从这时起不在记录里了。 */
  started: boolean
  /** 重新生成之前的回答。 */
  previous?: Answer | undefined
  painting?: ReturnType<typeof setTimeout> | undefined
}

/** 两次重画之间至少隔这么久：模型给得再快也不必每个字都画一次。不用动画帧，它在藏起来的窗口里不走。 */
const REPAINT = 40
/** 停止之后 Hub 还要收尾，这时提问会被拒绝：隔这些时间再试，一共约 5 秒。 */
const BUSY_WAITS = [100, 200, 400, 800, 1000, 1000, 1500]

/** 记住正在看哪一段：外壳可能丢掉藏着的页面，再打开时接着看。只有随机的标识，没有内容。 */
const REMEMBERED = 'amai.assistant.conversation'

export class Conversation {
  #state: ConversationState = { id: crypto.randomUUID(), turns: [], loading: false }
  #running: Running | undefined
  #preparation = 0
  readonly #listeners = new Set<() => void>()

  readonly subscribe = (listener: () => void): (() => void) => {
    this.#listeners.add(listener)
    return () => this.#listeners.delete(listener)
  }

  readonly snapshot = (): ConversationState => this.#state

  #set(change: Partial<ConversationState>): void {
    this.#state = { ...this.#state, ...change }
    for (const listener of this.#listeners) listener()
  }

  #update(key: string, change: Partial<Turn>): void {
    this.#set({ turns: this.#state.turns.map((turn) => (turn.key === key ? { ...turn, ...change } : turn)) })
  }

  // MARK: 换一段对话

  /** 开始新的对话。正在生成的回答随之停下。 */
  reset(): void {
    this.#cancel()
    localStorage.removeItem(REMEMBERED)
    this.#set({ id: crypto.randomUUID(), turns: [], loading: false, loadError: undefined })
  }

  /** 打开历史里的一段。已经在看的不重读，除非上次没有读出来。 */
  async open(id: string): Promise<void> {
    if (id === this.#state.id && !this.#state.loadError) return
    this.#cancel()
    localStorage.setItem(REMEMBERED, id)
    this.#set({ id, turns: [], loading: true, loadError: undefined })
    try {
      const messages = await transcript(id)
      if (this.#isLoading(id)) this.#set({ turns: turnsOf(messages), loading: false })
    } catch (error) {
      if (this.#isLoading(id)) this.#set({ loadError: error, loading: false })
    }
  }

  #isLoading(id: string): boolean {
    return this.#state.id === id && this.#state.loading
  }

  /** 页面被丢掉之前看的那一段。 */
  async restore(): Promise<void> {
    const id = localStorage.getItem(REMEMBERED)
    if (id) await this.open(id)
  }

  /** 在别处（设置里的"删除全部"）已经删掉的，不再留在面板上。 */
  async verify(): Promise<void> {
    const { id, turns } = this.#state
    if (this.#running || !turns.some((turn) => turn.recorded)) return
    const messages = await transcript(id).catch(() => undefined)
    if (messages?.length === 0 && this.#state.id === id && this.#state.turns === turns) this.reset()
  }

  // MARK: 提问

  /** 让 Hub 为下一个问题做准备：读屏幕、预热模型。失败不影响提问，不用告诉用户。 */
  async prepare(): Promise<void> {
    this.#preparation += 1
    const mine = this.#preparation
    try {
      const { summary } = await call(NodeAssistantService.method.prepareTurn, { sessionId: this.#state.id })
      if (mine === this.#preparation) this.#set({ context: summary })
    } catch {
      // 连不上 Hub 时另有说明。
    }
  }

  ask(question: string, { usesMemory = true, attachScreen = false }: { usesMemory?: boolean; attachScreen?: boolean } = {}): void {
    const text = question.trim()
    // 历史没有读出来时不接着问：用户看不到自己在接着哪一段。
    if (text === '' || this.#running || this.#state.loading || this.#state.loadError) return
    // 之前没有成功的原因说过就够了，新的问题发出之后不再留着。
    this.#start(newTurn(text, usesMemory), this.#state.turns.map(withoutError), attachScreen)
  }

  /** 把最后一个没有得到回答的问题再问一次。 */
  retry(attachScreen = false): void {
    const last = this.#state.turns.at(-1)
    if (!last || this.#running || last.question === '') return
    this.#start(newTurn(last.question, last.usesMemory), this.#state.turns.slice(0, -1), attachScreen)
  }

  /** 换一个回答：Hub 撤回最后一条回答，用同一个问题、同一份选中的文字再问一次。 */
  regenerate(): void {
    const last = this.#state.turns.at(-1)
    if (!last?.answer || this.#running) return
    const running = this.#begin(last.key, last.answer)
    this.#update(last.key, { status: 'searching', answer: undefined, error: undefined })
    void this.#read(running, { question: '', regenerate: true, includeMemory: last.usesMemory, attachScreen: false })
  }

  /** 停下来，已经显示的部分留着。 */
  stop(): void {
    const running = this.#running
    if (!running) return
    this.#cancel()
    // 还没有开始写就停下了重新生成：原来的回答还在。
    if (running.previous && !running.started) this.#update(running.key, { status: 'answered', answer: running.previous })
    else this.#update(running.key, { status: 'stopped', answer: partial(running.text) })
  }

  #start(turn: Turn, before: readonly Turn[], attachScreen: boolean): void {
    localStorage.setItem(REMEMBERED, this.#state.id)
    const running = this.#begin(turn.key)
    this.#set({ turns: [...before, turn] })
    void this.#read(running, { question: turn.question, regenerate: false, includeMemory: turn.usesMemory, attachScreen })
  }

  #begin(key: string, previous?: Answer): Running {
    const running: Running = { key, reading: new AbortController(), text: '', started: false, previous }
    this.#running = running
    return running
  }

  /** 不再读正在进行的回答。Hub 随之停下这一轮，并把它撤回。 */
  #cancel(): void {
    const running = this.#running
    if (!running) return
    this.#running = undefined
    clearTimeout(running.painting)
    running.reading.abort()
  }

  async #read(running: Running, request: Pick<AskRequest, 'question' | 'regenerate' | 'includeMemory' | 'attachScreen'>): Promise<void> {
    const { key, reading } = running
    // 屏幕上的内容总是带上：能不能发出、发出哪些由 Node 检查。翻译与润色要的选中文字也在里面。
    const events = this.#events({ ...request, sessionId: this.#state.id, includeLiveContext: true }, reading.signal)
    try {
      for await (const { event } of events) {
        if (reading.signal.aborted) return
        switch (event.case) {
          case 'context':
            running.started = true
            this.#preparation += 1
            this.#set({ context: event.value })
            this.#update(key, { status: 'writing', recorded: true })
            break
          case 'textDelta':
            running.text += event.value
            this.#paint(running)
            break
          case 'finished': {
            const { text, sources, messageId } = event.value
            this.#finish(running, { status: 'answered', answer: { text, sources, record: messageId } })
            return
          }
        }
      }
      // 没有说结束就断了：和出错一样，这一条没有写进记录。
      throw new ConnectError('the answer was cut off', Code.DataLoss)
    } catch (error) {
      if (reading.signal.aborted) return
      if (request.regenerate && !running.started) {
        if (hasNothingToRegenerate(error)) this.#askAgain(running, request)
        else this.#finish(running, { status: 'answered', answer: running.previous, error })
      } else {
        this.#finish(running, { status: 'unanswered', answer: partial(running.text), error })
      }
    }
  }

  /** 显示着的回答不在记录里了（Hub 没能写入，或在别处删掉了）：当作新的问题再问一次。 */
  #askAgain(running: Running, request: Pick<AskRequest, 'includeMemory'>): void {
    const turn = this.#state.turns.find(({ key }) => key === running.key)
    if (!turn) return
    const again = this.#begin(turn.key)
    void this.#read(again, { question: turn.question, regenerate: false, includeMemory: request.includeMemory, attachScreen: false })
  }

  /** 一次提问的事件。上一轮刚停下、还没收尾时等一会儿再问，不让用户看到一次没有意义的失败。 */
  async *#events(request: Omit<AskRequest, '$typeName' | '$unknown'>, signal: AbortSignal): AsyncGenerator<AskResponse, void> {
    for (const wait of [...BUSY_WAITS, undefined]) {
      try {
        for await (const { event } of stream(NodeAssistantService.method.ask, request, signal)) if (event) yield event
        return
      } catch (error) {
        if (wait === undefined || !isBusy(error)) throw error
      }
      await new Promise((resolve) => setTimeout(resolve, wait))
      if (signal.aborted) return
    }
  }

  /** 把收到的文字显示出来：第一段立即，之后的攒一小会儿一起。 */
  #paint(running: Running): void {
    if (running.painting !== undefined) return
    const { text } = running
    this.#update(running.key, { answer: partial(text) })
    running.painting = setTimeout(() => {
      running.painting = undefined
      if (running.text !== text) this.#paint(running)
    }, REPAINT)
  }

  #finish(running: Running, change: Partial<Turn>): void {
    clearTimeout(running.painting)
    this.#running = undefined
    this.#update(running.key, change)
  }

  // MARK: 删除

  /** 删除一条回答，问题留着。 */
  async removeAnswer(key: string): Promise<void> {
    const record = this.#state.turns.find((turn) => turn.key === key)?.answer?.record
    if (record) await deleteRecord(record)
    this.#update(key, { status: 'unanswered', answer: undefined, error: undefined })
  }

  /** 删除一个问题连同它的回答。全部删完时这段对话也不留在历史里。 */
  async removeTurn(key: string): Promise<void> {
    const { id, turns } = this.#state
    const recorded = pair(await transcript(id))
    const found = locate(
      recorded,
      turns,
      turns.findIndex((turn) => turn.key === key),
    )
    if (found && recorded.length === 1) await call(AssistantService.method.deleteAssistantSession, { sessionId: id })
    else for (const record of [...(found?.answer ? [found.answer.id] : []), ...(found?.questions ?? [])]) await deleteRecord(record)
    if (this.#state.id !== id) return
    const rest = this.#state.turns.filter((turn) => turn.key !== key)
    if (rest.length === 0) this.reset()
    else this.#set({ turns: rest })
  }
}

export function useConversation(conversation: Conversation): ConversationState {
  return useSyncExternalStore(conversation.subscribe, conversation.snapshot)
}

export function isAnswering({ turns }: Pick<ConversationState, 'turns'>): boolean {
  const status = turns.at(-1)?.status
  return status === 'searching' || status === 'writing'
}

function newTurn(question: string, usesMemory: boolean): Turn {
  return { key: crypto.randomUUID(), question, usesMemory, recorded: false, status: 'searching' }
}

function withoutError(turn: Turn): Turn {
  return turn.error === undefined ? turn : { ...turn, error: undefined }
}

function partial(text: string): Answer | undefined {
  return text === '' ? undefined : { text, sources: [], record: '' }
}

/** 契约里提问只有这一种 FAILED_PRECONDITION；重新生成还可能是没有可以撤回的回答。 */
function isBusy(error: unknown): boolean {
  return ConnectError.from(error).code === Code.FailedPrecondition && !hasNothingToRegenerate(error)
}

function hasNothingToRegenerate(error: unknown): boolean {
  const { code, rawMessage } = ConnectError.from(error)
  return code === Code.FailedPrecondition && rawMessage.includes('nothing to regenerate')
}

// MARK: 对话记录

async function transcript(sessionId: string): Promise<readonly AssistantMessage[]> {
  return (await call(AssistantService.method.getAssistantTranscript, { sessionId })).messages
}

/** 已经不在记录里的当作删好了。 */
async function deleteRecord(messageId: string): Promise<void> {
  try {
    await call(AssistantService.method.deleteAssistantMessage, { messageId })
  } catch (error) {
    if (!isNotFound(error)) throw error
  }
}

/** 记录里的一轮。同一个问题重试过几次时，记录里留着几条一样的，看起来是一个。 */
interface RecordedTurn {
  questions: string[]
  question: string
  answer?: AssistantMessage
}

function pair(messages: readonly AssistantMessage[]): RecordedTurn[] {
  const turns: RecordedTurn[] = []
  for (const message of messages) {
    const last = turns.at(-1)
    if (message.role === 'user') {
      if (last && !last.answer && last.question === message.text) last.questions.push(message.id)
      else turns.push({ questions: [message.id], question: message.text })
    } else if (message.role === 'assistant') {
      if (last && !last.answer) last.answer = message
      else turns.push({ questions: [], question: '', answer: message })
    }
  }
  return turns
}

export function turnsOf(messages: readonly AssistantMessage[]): Turn[] {
  return pair(messages).map(({ questions, question, answer }) => ({
    key: questions[0] ?? answer?.id ?? '',
    question,
    usesMemory: true,
    recorded: true,
    status: answer ? 'answered' : 'unanswered',
    ...(answer ? { answer: { text: answer.text, sources: answer.sources, record: answer.id } } : {}),
  }))
}

/** 正在看的第 `index` 轮在记录里是哪一轮。没有送到 Hub 的问题不在记录里，所以不能按序号对应。 */
function locate(recorded: readonly RecordedTurn[], turns: readonly Turn[], index: number): RecordedTurn | undefined {
  let from = 0
  for (const turn of turns.slice(0, index)) {
    const at = position(recorded, turn, from)
    if (at >= 0) from = at + 1
  }
  const turn = turns[index]
  return turn && recorded[position(recorded, turn, from)]
}

function position(recorded: readonly RecordedTurn[], { question, answer }: Turn, from: number): number {
  return recorded.findIndex((candidate, at) => at >= from && (answer?.record ? candidate.answer?.id === answer.record : !candidate.answer && candidate.question === question))
}
