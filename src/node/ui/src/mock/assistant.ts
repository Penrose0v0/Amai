/**
 * 助手的一部分状态：面板（Node）、对话记录与下一次回答（Hub）。
 *
 * 真的面板由快捷键唤出、跟着前台应用变化，浏览器里没有这些：经 `amaiMock.assistant` 制造，例如
 * `amaiMock.assistant.hide()`、`amaiMock.assistant.summon({ newSession: true })`、`amaiMock.assistant.next({ text: '…', holdAt: 5 })`。
 */
import { create, type MessageInitShape } from '@bufbuild/protobuf'
import { type AskRequest, PanelFocusSchema, type PanelState, PanelStateSchema } from '@/gen/amai/node/v1/assistant_pb'
import type { AssistantMemorySource } from '@/gen/amai/v1/assistant_pb'
import type { AssistantStatusSchema } from '@/gen/amai/v1/settings_pb'
import { Cell } from './cell'
import { seedConversations, type SeedSource } from './seed/assistant'
import type { MockOptions } from './world'

export interface RecordedMessage {
  id: string
  role: 'user' | 'assistant'
  text: string
  at: number
  sources: readonly SeedSource[]
}

export interface RecordedConversation {
  title: string
  updatedAt: number
  messages: RecordedMessage[]
}

/** 出错的方式。'cut off' 是流没有结束就断了，其余是 Node 与 Hub 会给出的几种错误。 */
export type ReplyFailure = 'unreachable' | 'not configured' | 'model' | 'busy' | 'unpaired' | 'cut off'

/** 一次回答怎样进行。没有给出的项照常。 */
export interface Reply {
  text?: string
  sources?: readonly SeedSource[]
  /** 给出这么多个字之后停住，直到 `release()`；0 是上下文已经给出、还没有一个字，-1 是还在检索。 */
  holdAt?: number
  /** 一开始就被拒绝（start，问题没有写进记录）、给出上下文之后（context）或文字给到一半时（middle）出错。 */
  fails?: { at: 'start' | 'context' | 'middle'; how: ReplyFailure }
}

type Focus = MessageInitShape<typeof PanelFocusSchema>

const EDITOR: Focus = { appId: 'com.apple.dt.Xcode', appName: 'Xcode', windowTitle: 'SyncEngine.swift — Lumen' }

export class MockAssistant {
  readonly panel: Cell<PanelState>
  readonly conversations = new Map<string, RecordedConversation>()
  /** 前台是被排除的应用时，屏幕没有读取的原因。 */
  blockedReason: string | undefined
  /** 助手为什么不能用：给出时代替按设置得出的结论。 */
  problem: MessageInitShape<typeof AssistantStatusSchema> | undefined
  /** 各个阶段等多久（毫秒）：检索、想第一个字、每一小段文字。 */
  pace = { searching: 450, thinking: 350, writing: 24 }
  /** 停止之后还要这么久（毫秒），同一段对话才能再提问。 */
  windsDownFor = 0

  // 收到过的调用，按先后。
  readonly asked: AskRequest[] = []
  readonly prepared: string[] = []
  readonly openedSources: AssistantMemorySource[] = []
  settingsOpened = 0

  readonly #replies: Reply[] = []
  readonly #waiting = new Set<() => void>()
  #released = false

  constructor({ locale, now, scale }: MockOptions) {
    this.panel = new Cell(create(PanelStateSchema, { visible: true, shownCount: 1n, focus: { ...EDITOR, revision: 1n } }))
    if (scale === 'empty') return
    for (const { id, updatedAt, turns } of seedConversations({ locale, now, large: scale === 'large' })) {
      const messages = turns.flatMap(({ question, answer }, index): RecordedMessage[] => {
        const at = updatedAt - (turns.length - index) * 60_000
        const asked: RecordedMessage = { id: `${id}-${index}-question`, role: 'user', text: question, at, sources: [] }
        return answer ? [asked, { id: `${id}-${index}-answer`, role: 'assistant', text: answer.text, at: at + 9000, sources: answer.sources }] : [asked]
      })
      this.conversations.set(id, { title: titleOf(messages[0]!.text), updatedAt, messages })
    }
  }

  // 面板

  #change(state: Partial<PanelState>): void {
    this.panel.set({ ...this.panel.value, ...state })
  }

  /** 像按了快捷键那样唤出面板。`newSession` 是关上了三分钟以上。 */
  summon({ newSession = false }: { newSession?: boolean } = {}): void {
    // 与 Node 一样分两步：先读好焦点、决定要不要新的对话，再显示。
    this.#change({ startNewSession: newSession })
    this.#change({ visible: true, shownCount: this.panel.value.shownCount + 1n })
  }

  hide(): void {
    this.#change({ visible: false })
  }

  /** 前台换成另一个窗口，或选中了别的文字。没有给出的项是空的。 */
  look(focus: Focus = EDITOR): void {
    this.blockedReason = undefined
    this.#change({ focus: create(PanelFocusSchema, { ...focus, revision: (this.panel.value.focus?.revision ?? 0n) + 1n }) })
  }

  /** 前台换成一个不允许读取的应用：焦点是空的，原因只在准备与提问的摘要里。 */
  block(reason = 'excluded_app'): void {
    this.look({})
    this.blockedReason = reason
  }

  setOptions(options: Partial<Pick<PanelState, 'pinned' | 'attachScreen'>>): void {
    this.#change(options)
  }

  // 回答

  /** 接下来的几次提问依次照这些来，用完之后回到缺省的回答。 */
  next(...replies: readonly Reply[]): void {
    this.#replies.push(...replies)
  }

  takeReply(): Reply {
    return this.#replies.shift() ?? {}
  }

  /** 停在这里，直到 `release()` 或取消。 */
  async hold(signal: AbortSignal): Promise<void> {
    if (signal.aborted) return
    if (this.#released) {
      this.#released = false
      return
    }
    await new Promise<void>((resolve) => {
      const done = () => {
        this.#waiting.delete(done)
        signal.removeEventListener('abort', done)
        resolve()
      }
      this.#waiting.add(done)
      signal.addEventListener('abort', done)
    })
  }

  /** 还没有停下来时先记着：看到文字就放行的人不用等它真的停住。 */
  release(): void {
    this.#released = this.#waiting.size === 0
    for (const resume of [...this.#waiting]) resume()
  }
}

/** 与 Hub 相同：第一行，至多 60 个字。 */
export function titleOf(question: string): string {
  return [...(question.trim().split('\n')[0] ?? '')].slice(0, 60).join('')
}
