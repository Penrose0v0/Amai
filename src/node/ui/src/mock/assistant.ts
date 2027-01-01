/**
 * 助手的一部分状态：面板、对话与下一次回答、等待批准的操作。
 *
 * 真的面板由快捷键唤出、跟着前台应用变化，回答与要批准的操作来自 Amai Agent，浏览器里没有这些：经 `amaiMock.assistant` 制造，例如
 * `amaiMock.assistant.summon()`、`amaiMock.assistant.next({ text: '…', holdAt: 5 })`、`amaiMock.assistant.request({ … })`。
 */
import { create, type MessageInitShape } from '@bufbuild/protobuf'
import { timestampFromMs } from '@bufbuild/protobuf/wkt'
import type { AgentProblemSchema } from '@/gen/amai/node/v1/agent_pb'
import {
  type ApprovalChoice,
  type Conversation,
  ConversationSchema,
  type Exchange,
  ExchangeSchema,
  ExchangeStatus,
  PanelFocusSchema,
  type PanelState,
  PanelStateSchema,
  type PendingApproval,
  PendingApprovalSchema,
  type SentFile,
  SentFileSchema,
  type StopLeaseRequest,
  type WatchApprovalsResponse,
  WatchApprovalsResponseSchema,
} from '@/gen/amai/node/v1/assistant_pb'
import type { AssistantMemorySource } from '@/gen/amai/v1/assistant_pb'
import { DeviceLeaseSchema } from '@/gen/amai/v1/device_control_pb'
import { Cell } from './cell'
import { seedConversations, type SeedSource } from './seed/assistant'
import type { MockOptions } from './world'

export type Problem = MessageInitShape<typeof AgentProblemSchema>

/** 一次回答怎样进行。没有给出的项照常。 */
export interface Reply {
  text?: string
  sources?: readonly SeedSource[]
  /** 依次用过的工具。`fails` 是没有做成。 */
  tools?: readonly { name?: string; title?: string; input?: Record<string, string>; detail?: string; result?: string; fails?: boolean }[]
  /** 没有得到允许的操作。 */
  denied?: readonly string[]
  /** 停在这里，直到 `release()`：给出这么多个字之后（0 是还没有一个字），`'sending'` 是还没有交给 Agent，`'tool'` 是正在用最后一个工具。 */
  holdAt?: number | 'sending' | 'tool'
  /** 没有执行：全是不能发出的内容，或者是别的原因。 */
  refused?: 'withheld' | Problem
  /** 执行了，文字给到一半时出错。 */
  fails?: Problem
}

type Answering = Partial<Pick<Conversation, 'backend' | 'model' | 'permissions' | 'effort'>>

/** 一段对话。标识在第一次交给 Agent 之后才有。 */
export interface MockConversation {
  id: string
  archived: boolean
  title: string
  updatedAt: number
  loading: boolean
  exchanges: readonly Exchange[]
  /** 选过的；没有选过的用 Agent 的设置。 */
  answering?: Answering
  /** 正在发送或执行的一轮。 */
  running?: AbortController | undefined
}

/** 发出之前被拦下的行，与 Node 写给模型看的一句相同。 */
export const WITHHELD_LINE = '[line withheld: it mentions a password, verification code or similar]'

type Focus = MessageInitShape<typeof PanelFocusSchema>

const EDITOR: Focus = { appId: 'com.apple.dt.Xcode', appName: 'Xcode', windowTitle: 'SyncEngine.swift — Lumen' }

export class MockAssistant {
  readonly panel: Cell<PanelState>
  /** 面板里的这一段。 */
  readonly shown: Cell<Conversation>
  /** Agent 的与以前的内置助手留下的，不含还没有问过的。 */
  readonly conversations = new Set<MockConversation>()
  readonly approvals = new Cell<WatchApprovalsResponse>(create(WatchApprovalsResponseSchema))
  /** 各个阶段等多久（毫秒）：发送、用一个工具、想第一个字、每一小段文字。 */
  pace = { sending: 350, tool: 500, thinking: 350, writing: 24 }

  /** 发送过的文件，按标识。 */
  readonly files = new Map<string, { file: SentFile; data: Blob }>()
  /** 交出来、等着随下一个问题发送的。 */
  readonly prepared = new Map<string, { name: string; pieces: BlobPart[] }>()

  // 收到过的调用，按先后。
  readonly asked: string[] = []
  readonly openedSources: AssistantMemorySource[] = []
  readonly decisions: { id: string; choice: ApprovalChoice }[] = []
  readonly stoppedLeases: StopLeaseRequest[] = []

  /** 新的对话沿用的。 */
  #chosen: Answering = {}
  #current: MockConversation = newConversation()
  readonly #replies: Reply[] = []
  readonly #waiting = new Set<() => void>()
  #released = false

  constructor({ locale, now, scale }: MockOptions) {
    this.panel = new Cell(create(PanelStateSchema, { visible: true, shownCount: 1n, focus: EDITOR }))
    this.shown = new Cell(asShown(this.#current))
    if (scale === 'empty') return
    for (const { id, archived = false, updatedAt, turns } of seedConversations({ locale, now, large: scale === 'large' })) {
      const exchanges = turns.map(({ question, answer }, index) =>
        create(ExchangeSchema, {
          id: `${id}-${index}`,
          question,
          answer: answer?.text ?? '',
          sources: [...(answer?.sources ?? [])],
          status: answer ? ExchangeStatus.COMPLETE : ExchangeStatus.INTERRUPTED,
        }),
      )
      this.conversations.add({ id, archived, title: titleOf(turns[0]!.question), updatedAt, loading: false, exchanges })
    }
  }

  // 面板

  #change(state: Partial<PanelState>): void {
    this.panel.set({ ...this.panel.value, ...state })
  }

  /** 像按了快捷键那样唤出面板。 */
  summon(): void {
    this.#change({ visible: true, shownCount: this.panel.value.shownCount + 1n })
  }

  hide(): void {
    this.#change({ visible: false })
  }

  /** 前台换成另一个窗口，或选中了别的文字。没有给出的项是空的。 */
  look(focus: Focus = EDITOR): void {
    this.#change({ focus: create(PanelFocusSchema, focus) })
  }

  /** 前台换成一个不允许读取的应用。 */
  block(): void {
    this.look({ screenBlocked: true })
  }

  setOptions(options: Partial<Pick<PanelState, 'pinned' | 'attachScreen'>>): void {
    this.#change(options)
  }

  // 对话

  get current(): MockConversation {
    return this.#current
  }

  /** 面板换成另一段；没有给出时是新的一段。原来的那段照常执行。 */
  show(conversation: MockConversation = { ...newConversation(), answering: this.#chosen }): void {
    this.#current = conversation
    this.shown.set(asShown(conversation))
  }

  /** 换由谁回答、问到什么程度。「全部直接允许」只用于这一段。 */
  choose(choice: Answering): void {
    this.update(this.#current, { answering: { ...this.#current.answering, ...choice } })
    const { permissions = this.#chosen.permissions, ...model } = choice
    this.#chosen = { ...this.#chosen, ...model, ...(permissions && permissions !== 'approve-all' ? { permissions } : {}) }
  }

  /** 收下一个问题里的文件。有不认识的时没有。 */
  takeFiles(ids: readonly string[]): SentFile[] | undefined {
    const files = ids.map((id) => {
      const prepared = this.prepared.get(id)
      if (!prepared) return this.files.get(id)?.file
      const type = typeOf(prepared.name)
      const data = new Blob(prepared.pieces, { type })
      const file = create(SentFileSchema, { id: `file-${this.files.size + 1}`, name: prepared.name, type, size: BigInt(data.size) })
      this.files.set(file.id, { file, data })
      return file
    })
    this.prepared.clear()
    return files.every((file) => file !== undefined) ? files : undefined
  }

  update(conversation: MockConversation, change: Partial<MockConversation>): void {
    Object.assign(conversation, change)
    if (conversation === this.#current) this.shown.set(asShown(conversation))
  }

  // 等待批准的操作

  /** 又有一项操作等用户决定。缺省两分钟后到期。 */
  request(approval: MessageInitShape<typeof PendingApprovalSchema>): PendingApproval {
    const pending = create(PendingApprovalSchema, { expireTime: timestampFromMs(Date.now() + 120_000), ...approval })
    this.approvals.set({ ...this.approvals.value, approvals: [...this.approvals.value.approvals, pending] })
    return pending
  }

  /** 这一项有了结果，或者到时间了。 */
  settle(id: string): void {
    this.approvals.set({ ...this.approvals.value, approvals: this.approvals.value.approvals.filter((approval) => approval.id !== id) })
  }

  /** 用户选过"一段时间内允许"的一项。 */
  lease(lease: MessageInitShape<typeof DeviceLeaseSchema>): void {
    this.approvals.set({ ...this.approvals.value, leases: [...this.approvals.value.leases, create(DeviceLeaseSchema, lease)] })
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

function typeOf(name: string): string {
  const ending = name.split('.').at(-1)?.toLowerCase() ?? ''
  const images: Record<string, string> = { png: 'image/png', jpg: 'image/jpeg', jpeg: 'image/jpeg', gif: 'image/gif', webp: 'image/webp', svg: 'image/svg+xml' }
  return images[ending] ?? (ending === 'pdf' ? 'application/pdf' : 'text/plain')
}

function newConversation(): MockConversation {
  return { id: '', archived: false, title: '', updatedAt: 0, loading: false, exchanges: [] }
}

function asShown({ id, archived, loading, exchanges, running, answering }: MockConversation): Conversation {
  return create(ConversationSchema, {
    id,
    archived,
    loading,
    backend: id && !archived ? 'claude' : '',
    ...answering,
    exchanges: [...exchanges],
    busy: running !== undefined,
    withheldLine: WITHHELD_LINE,
  })
}

/** 第一行，至多 60 个字。 */
export function titleOf(question: string): string {
  return [...(question.trim().split('\n')[0] ?? '')].slice(0, 60).join('')
}
