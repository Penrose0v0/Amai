/**
 * 模拟的 Hub 与 Node 的全部状态。服务实现（services/）从这里读写；端到端测试与浏览器控制台经 `window.amaiMock` 拿到它，
 * 用来制造界面自己造不出来的情况：断开 Hub、别处的修改、菜单栏发来的跳转。
 */
import type { MessageInitShape } from '@bufbuild/protobuf'
import type { HandlerContext } from '@connectrpc/connect'
import { HubPhase, Platform, RecordingState, type WatchNavigationResponseSchema, type Window } from '@/gen/amai/node/v1/node_pb'
import type { IdentifyPeopleResult } from '@/gen/amai/v1/people_pb'
import type { Locale } from '@/lib/i18n'
import { platform } from '@/lib/platform'
import { MockAssistant } from './assistant'
import { Cell } from './cell'
import { ExportScenario } from './exports'
import { seedStore, type Scale } from './seed'
import { Store } from './store'

export interface MockOptions {
  locale: Locale
  scale: Scale
  /** 每次调用之前等多久（毫秒）：看读取中的样子。 */
  delay: number
  now: Date
}

export interface NodeState {
  recording: RecordingState
  hub: HubPhase
  remote: boolean
  onboardingRequired: boolean
}

export type Destination = NonNullable<MessageInitShape<typeof WatchNavigationResponseSchema>['destination']>

export class MockWorld {
  readonly store = new Store()
  readonly exports = new ExportScenario()
  readonly node = new Cell<NodeState>({ recording: RecordingState.RUNNING, hub: HubPhase.CONNECTED, remote: false, onboardingRequired: false })
  readonly navigation = new Cell<{ window: Window; destination: Destination } | undefined>(undefined)
  /** 交给系统浏览器打开的地址与页面：只记下来，不真的打开。 */
  readonly opened: string[] = []
  readonly options: MockOptions
  readonly assistant: MockAssistant
  /** 换掉"识别人物"的缺省做法（没有模型，稍等一会儿、什么也没找到）：制造有发现、没做完与出错的情况。 */
  identifyPeople: ((context: HandlerContext) => Promise<IdentifyPeopleResult>) | undefined

  constructor(options: MockOptions) {
    this.options = options
    seedStore(this.store, options)
    this.assistant = new MockAssistant(options)
  }

  get platform(): Platform {
    return platform() === 'windows' ? Platform.WINDOWS : Platform.MACOS
  }

  get reachable(): boolean {
    return this.node.value.hub === HubPhase.CONNECTED
  }

  /** 断开或恢复与 Hub 的连接。恢复之后界面要整体重读：断开期间的变更补不回来。 */
  setReachable(reachable: boolean): void {
    this.node.set({ ...this.node.value, hub: reachable ? HubPhase.CONNECTED : HubPhase.UNREACHABLE })
    if (reachable) this.store.changes.set({ changes: [], resetRequired: true })
  }

  /** 像点了菜单栏里的一项那样，让一个窗口跳到某处。 */
  navigate(window: Window, destination: Destination): void {
    this.navigation.set({ window, destination })
  }
}

declare global {
  interface Window {
    amaiMock?: MockWorld
  }
}
