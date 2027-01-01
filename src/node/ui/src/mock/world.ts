/**
 * 模拟的 Hub 与 Node 的全部状态。服务实现（services/）从这里读写；端到端测试与浏览器控制台经 `window.amaiMock` 拿到它，
 * 用来制造界面自己造不出来的情况：断开 Hub、别处的修改、菜单栏发来的跳转。
 */
import type { DescMessage, DescMethod, DescMethodUnary, MessageInitShape, MessageShape } from '@bufbuild/protobuf'
import type { ConnectError, HandlerContext } from '@connectrpc/connect'
import { type DeviceControl, DeviceControlState, HubPhase, type NodeStatusSchema, OpenAtLogin, Platform, RecordingState, type WatchNavigationResponseSchema, type Window } from '@/gen/amai/node/v1/node_pb'
import type { IdentifyPeopleResult } from '@/gen/amai/v1/people_pb'
import type { Locale } from '@/lib/i18n'
import { platform } from '@/lib/platform'
import { MockAgent } from './agent'
import { MockAssistant } from './assistant'
import { Cell } from './cell'
import { ExportScenario } from './exports'
import { seedStore, type Scale } from './seed'
import { Store } from './store'

export interface MockOptions {
  locale: Locale
  /** 系统的地区与时制，接在语言后面（`GB-u-hc-h23`）。没有时按语言的习惯。 */
  region?: string
  scale: Scale
  /** 每次调用之前等多久（毫秒）：看读取中的样子。 */
  delay: number
  now: Date
  /** 第一次运行：什么都还没有选过。 */
  fresh: boolean
  /** 助手用的 Amai Agent 的状况，见 agent.ts。没有给出、或不认识时按平台与是否第一次运行。 */
  agent: string | null
}

export interface NodeState {
  recording: RecordingState
  hub: HubPhase
  remote: boolean
  onboardingRequired: boolean
  /** 允不允许这台设备被操作。 */
  deviceControl: Pick<DeviceControl, 'allowed' | 'state'>
  /** 盖在由上面几项推出来的状态之上，见 `report`。 */
  reported?: NodeReport
}

type NodeReport = Partial<Extract<MessageInitShape<typeof NodeStatusSchema>, { $typeName?: never }>>

export type Destination = NonNullable<MessageInitShape<typeof WatchNavigationResponseSchema>['destination']>

export class MockWorld {
  readonly store = new Store()
  readonly exports = new ExportScenario()
  readonly node = new Cell<NodeState>({
    recording: RecordingState.RUNNING,
    hub: HubPhase.CONNECTED,
    remote: false,
    onboardingRequired: false,
    deviceControl: { allowed: false, state: DeviceControlState.UNSPECIFIED },
  })
  readonly navigation = new Cell<{ window: Window; destination: Destination } | undefined>(undefined)
  /** 交给系统打开的地址、页面、文件夹与设置页，重新启动，以及不用再问的配对请求：只记下来，不真的做。 */
  readonly opened: string[] = []
  /** 系统里登记的「登录时打开」。用户在系统设置里也能改它；`needsApproval` 是登记之后还要用户允许。 */
  readonly loginItem: { state: OpenAtLogin; needsApproval: boolean } = { state: OpenAtLogin.OFF, needsApproval: false }
  /** 删不掉的旧数据（正被别的程序打开、没有权限）。 */
  readonly lockedLeftovers = new Set<string>()
  readonly options: MockOptions
  readonly agent: MockAgent
  readonly assistant: MockAssistant
  /** 换掉"识别人物"的缺省做法（没有模型，稍等一会儿、什么也没找到）：制造有发现、没做完与出错的情况。 */
  identifyPeople: ((context: HandlerContext) => Promise<IdentifyPeopleResult>) | undefined
  readonly #failures = new Map<string, ConnectError>()
  readonly #adjustments = new Map<string, (reply: unknown) => void>()

  constructor(options: MockOptions) {
    this.options = options
    seedStore(this.store, options)
    this.agent = new MockAgent(options.agent, { fresh: options.fresh, empty: options.scale === 'empty' })
    this.assistant = new MockAssistant(options)
  }

  get platform(): Platform {
    return platform() === 'windows' ? Platform.WINDOWS : Platform.MACOS
  }

  get reachable(): boolean {
    return this.node.value.hub === HubPhase.CONNECTED
  }

  /** 断开或恢复与 Hub 的连接。与真的 Node 一样，恢复本身不是一次变更：变更流上什么也不来，界面只能从状态里知道。 */
  setReachable(reachable: boolean): void {
    this.node.set({ ...this.node.value, hub: reachable ? HubPhase.CONNECTED : HubPhase.UNREACHABLE })
  }

  /** Node 报告给出的这几项，其余照旧：各种问题、升级数据库的进度、积压。 */
  report(status: NodeReport): void {
    this.node.set({ ...this.node.value, reported: { ...this.node.value.reported, ...status } })
  }

  /** 从现在起这个方法总是失败，不会真的写入；直到 `recover`。 */
  fail(method: DescMethod, error: ConnectError): void {
    this.#failures.set(methodKey(method), error)
  }

  recover(method: DescMethod): void {
    this.#failures.delete(methodKey(method))
  }

  /** 从现在起改一改这个方法的回答：少见的取值不必都做成选项。 */
  adjust<O extends DescMessage>(method: DescMethodUnary<DescMessage, O>, change: (reply: MessageShape<O>) => void): void {
    this.#adjustments.set(methodKey(method), change as (reply: unknown) => void)
  }

  failure(method: DescMethod): ConnectError | undefined {
    return this.#failures.get(methodKey(method))
  }

  adjusted<Reply>(method: DescMethod, reply: Reply): Reply {
    this.#adjustments.get(methodKey(method))?.(reply)
    return reply
  }

  /** 像点了菜单栏里的一项那样，让一个窗口跳到某处。 */
  navigate(window: Window, destination: Destination): void {
    this.navigation.set({ window, destination })
  }
}

function methodKey(method: DescMethod): string {
  return `${method.parent.typeName}/${method.name}`
}

declare global {
  interface Window {
    amaiMock?: MockWorld
  }
}
