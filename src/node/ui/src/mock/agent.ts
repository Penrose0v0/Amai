/**
 * 助手用的 Amai Agent 与设备操控的状态。服务实现在 services/agent.ts。
 *
 * 界面自己走不到的情况经 `amaiMock.agent` 制造，例如 `amaiMock.agent.become('offline')`、
 * `amaiMock.agent.refuse({ kind: AgentProblemKind.REFUSED, code: 'busy' })`、`amaiMock.agent.set({ canInstall: false })`。
 */
import { create, type MessageInitShape } from '@bufbuild/protobuf'
import {
  AgentProblemKind,
  type AgentProblemSchema,
  type AgentState,
  AgentStateSchema,
  AgentStatus,
  BackendLogin,
  type MemoryLinkSchema,
  MemoryLinkStatus,
} from '@/gen/amai/node/v1/agent_pb'
import { type AttachedDevice, DeviceCapability, type DeviceGrant, DeviceGrantMode } from '@/gen/amai/v1/device_control_pb'
import { AGENT_PRINCIPAL } from '@/lib/agent'
import { platform } from '@/lib/platform'
import { Cell } from './cell'

const PORT = 7718
export const AGENT_ADDRESSES = [`192.0.2.10:${PORT}`, `demo-mac.local:${PORT}`]
export const OTHER_MACHINE = { name: 'Demo Studio', address: `192.0.2.20:${PORT}` }

/** 查询参数 `agent` 的取值。`local` 装在这台设备上，`remote` 在另一台机器上，其余都是 `remote` 出了状况，或停用了。 */
const SCENARIOS = ['none', 'local', 'remote', 'disabled', 'connecting', 'offline', 'unpaired'] as const
export type AgentScenario = (typeof SCENARIOS)[number]

type Init<Schema extends typeof AgentStateSchema | typeof AgentProblemSchema | typeof MemoryLinkSchema> = Extract<MessageInitShape<Schema>, { $typeName?: never }>
export type AgentChange = Omit<Init<typeof AgentStateSchema>, '$typeName'>
export type ProblemInit = Omit<Init<typeof AgentProblemSchema>, '$typeName'>

export class MockAgent {
  readonly state: Cell<AgentState>
  /** 现在连着、允许操作的其他设备。这台设备由 `NodeState.deviceControl` 决定。 */
  attached: Pick<AttachedDevice, 'deviceId' | 'capabilities'>[] = []
  /** 这台设备做得到的事：缺少系统权限时少几项。 */
  capabilities = [DeviceCapability.VIEW, DeviceCapability.OPEN, DeviceCapability.COMMAND, DeviceCapability.INPUT]
  grants: Pick<DeviceGrant, 'principal' | 'deviceId' | 'capability' | 'mode'>[] = []
  #refusals: ProblemInit[] = []

  constructor(scenario: string | null, { fresh, empty }: { fresh: boolean; empty: boolean }) {
    const supported = platform() !== 'windows'
    this.state = new Cell(
      create(AgentStateSchema, { status: AgentStatus.NOT_SET_UP, canInstall: supported, platformSupported: supported, memory: { status: MemoryLinkStatus.UNSPECIFIED } }),
    )
    this.become(SCENARIOS.find((known) => known === scenario) ?? (fresh ? 'none' : supported ? 'local' : 'remote'))
    if (this.state.value.status === AgentStatus.NOT_SET_UP || empty) return
    this.#grant('mock-device', DeviceCapability.VIEW, DeviceGrantMode.ALLOW)
    this.#grant('mock-device', DeviceCapability.OPEN, DeviceGrantMode.ALLOW)
    this.#grant('mock-device', DeviceCapability.COMMAND, DeviceGrantMode.ASK)
    this.#grant('mock-laptop', DeviceCapability.VIEW, DeviceGrantMode.ASK)
  }

  set(change: AgentChange): void {
    // 带着类型名的会被 `create` 当成已经建好的消息，里面新给出的几项就不会补全。
    const { $typeName: _, ...current } = this.state.value
    this.state.set(create(AgentStateSchema, { ...current, ...change }))
  }

  /** 换一种状况，从头开始。 */
  become(scenario: AgentScenario): void {
    this.set({ status: AgentStatus.NOT_SET_UP, enabled: false, local: false, place: '', settings: undefined, statusProblem: undefined, problem: undefined, reachableAddresses: [] })
    this.linkMemory({ status: MemoryLinkStatus.UNSPECIFIED })
    if (scenario === 'none') return
    this.connected(scenario === 'local' ? undefined : OTHER_MACHINE.name)
    this.linkMemory({ status: MemoryLinkStatus.CONNECTED, tools: 6 })
    if (scenario === 'disabled') this.set({ status: AgentStatus.DISABLED, enabled: false })
    if (scenario === 'connecting') this.set({ status: AgentStatus.CONNECTING })
    if (scenario === 'offline') this.set({ status: AgentStatus.OFFLINE, statusProblem: { kind: AgentProblemKind.UNREACHABLE } })
    if (scenario === 'unpaired') this.set({ status: AgentStatus.NEEDS_PAIRING, statusProblem: { kind: AgentProblemKind.UNAUTHORIZED } })
    if (scenario !== 'local' && scenario !== 'remote') this.linkMemory({ status: MemoryLinkStatus.UNSPECIFIED })
  }

  /** 连上了一个 Agent。`machine` 没有给出时是装在这台设备上的。 */
  connected(machine?: string): void {
    this.set({
      status: AgentStatus.CONNECTED,
      statusProblem: undefined,
      enabled: true,
      local: machine === undefined,
      place: machine ?? 'Demo Mac',
      settings: this.state.value.settings ?? {
        version: '0.4.2',
        machine: machine ?? 'Demo Mac',
        defaultBackend: 'claude',
        permissions: 'approve-reads',
        backends: [
          { name: 'claude', installed: true, login: BackendLogin.OWN },
          { name: 'codex', installed: true, login: BackendLogin.NONE },
          { name: 'pi', installed: false, login: BackendLogin.UNSPECIFIED },
        ],
        openToNetwork: machine !== undefined,
      },
    })
  }

  linkMemory(link: Omit<Init<typeof MemoryLinkSchema>, '$typeName'>): void {
    this.set({ memory: { opensNetwork: this.state.value.memory?.opensNetwork ?? false, ...link } })
  }

  /** 接下来的操作依次因为这些原因没有做成。 */
  refuse(...problems: readonly ProblemInit[]): void {
    this.#refusals.push(...problems)
  }

  takeRefusal(): ProblemInit | undefined {
    return this.#refusals.shift()
  }

  /** `UNSPECIFIED` 是撤销。 */
  setGrant(grant: MockAgent['grants'][number]): void {
    const { principal, deviceId, capability, mode } = grant
    const revokes = (one: typeof grant) =>
      one.principal === principal &&
      one.deviceId === deviceId &&
      (one.capability === capability || (mode === DeviceGrantMode.UNSPECIFIED && capability === DeviceCapability.VIEW && one.capability === DeviceCapability.INPUT))
    this.grants = this.grants.filter((one) => !revokes(one))
    if (mode !== DeviceGrantMode.UNSPECIFIED) this.grants.push({ principal, deviceId, capability, mode })
  }

  #grant(deviceId: string, capability: DeviceCapability, mode: DeviceGrantMode): void {
    this.setGrant({ principal: AGENT_PRINCIPAL, deviceId, capability, mode })
  }
}
