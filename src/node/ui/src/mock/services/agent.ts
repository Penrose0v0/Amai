/** Amai Agent 的连接、设置与个人记忆的授权（Node），以及哪个 Agent 能在哪台设备上做什么（Hub）。 */
import { Code, ConnectError, type ServiceImpl } from '@connectrpc/connect'
import {
  AgentPairingStep,
  AgentProblemKind,
  type AgentService,
  type AgentSettings,
  type AgentSettingsChange,
  AgentStatus,
  BackendLogin,
  MemoryLinkStatus,
} from '@/gen/amai/node/v1/agent_pb'
import { DeviceControlState } from '@/gen/amai/node/v1/node_pb'
import { PrivacyLevel } from '@/gen/amai/v1/common_pb'
import { DeviceCapability, type DeviceControlService, DeviceGrantMode } from '@/gen/amai/v1/device_control_pb'
import { AGENT_PRINCIPAL } from '@/lib/agent'
import { AGENT_ADDRESSES, OTHER_MACHINE, type ProblemInit } from '../agent'
import type { MockWorld } from '../world'
import { PAIRING_CODE, pause, type hubServices } from './hub'

/** 与 Agent 来回一次的时间。测试里不用真的等。 */
const ROUND_TRIP = import.meta.env.MODE === 'test' ? 40 : 700

/** 输入这些主机名（后面可以跟域名，例如 `expired.local`）时，走到哪一步、为什么失败。其余的地址都能配对。 */
const FAILURES: Partial<Record<string, { at: AgentPairingStep; problem: ProblemInit }>> = {
  unreachable: { at: AgentPairingStep.REQUESTING, problem: { kind: AgentProblemKind.UNREACHABLE } },
  busy: { at: AgentPairingStep.REQUESTING, problem: { kind: AgentProblemKind.REFUSED, code: 'rate_limited', message: 'Too many pairing requests. Try again in a few minutes.' } },
  outdated: { at: AgentPairingStep.REQUESTING, problem: { kind: AgentProblemKind.MALFORMED } },
  expired: { at: AgentPairingStep.CHECKING, problem: { kind: AgentProblemKind.REFUSED, code: 'not_found' } },
  impostor: { at: AgentPairingStep.CHECKING, problem: { kind: AgentProblemKind.NOT_VERIFIED } },
  keychain: { at: AgentPairingStep.CHECKING, problem: { kind: AgentProblemKind.SECRET_STORE } },
}
/** 第一次核对验证码时网络断了一下，再试就好。 */
const FLAKY = 'flaky'

const hostOf = (address: string) => address.split(/[.:]/)[0] ?? ''

export function agentServices(world: MockWorld, hub: Pick<ReturnType<typeof hubServices>, 'accessGrants'>) {
  const { agent } = world
  const state = () => agent.state.value
  const never = new AbortController().signal

  /** 安装、启用、停用、移除：做完才返回，原因留在 `problem`。 */
  const work = async (body: () => void) => {
    if (state().working) return {}
    agent.set({ working: true, problem: undefined })
    await pause(ROUND_TRIP, never)
    const problem = agent.takeRefusal()
    if (!problem) body()
    agent.set({ working: false, problem })
    return {}
  }

  // 配对

  let attempt = { cancel: new AbortController(), address: '', codesLeft: 0, dropsConnection: false }
  const pairing = (step: AgentPairingStep, problem?: ProblemInit) => agent.set({ pairing: { step, address: attempt.address, problem } })
  const failsAt = (step: AgentPairingStep): boolean => {
    const failure = FAILURES[hostOf(attempt.address)]
    if (failure?.at !== step) return false
    pairing(AgentPairingStep.ADDRESS, failure.problem)
    return true
  }
  const check = async (code: string) => {
    await pause(ROUND_TRIP, attempt.cancel.signal)
    if (attempt.dropsConnection) {
      attempt.dropsConnection = false
      pairing(AgentPairingStep.CODE, { kind: AgentProblemKind.UNREACHABLE })
    } else if (code.replace(/[\s-]/g, '').toUpperCase() !== PAIRING_CODE.replace('-', '')) {
      attempt.codesLeft -= 1
      if (attempt.codesLeft > 0) pairing(AgentPairingStep.CODE, { kind: AgentProblemKind.WRONG_CODE, attemptsLeft: attempt.codesLeft })
      else pairing(AgentPairingStep.ADDRESS, { kind: AgentProblemKind.TOO_MANY_WRONG_CODES })
    } else if (!failsAt(AgentPairingStep.CHECKING)) {
      agent.set({ pairing: undefined })
      agent.connected(OTHER_MACHINE.name)
      if (state().memory?.status === MemoryLinkStatus.UNSPECIFIED) agent.linkMemory({ status: MemoryLinkStatus.OFF, opensNetwork: opensNetwork() })
    }
  }
  /** Agent 在另一台机器上、Hub 在这台设备上时，它才需要从网络连过来。 */
  const opensNetwork = () => !state().local && !world.node.value.remote

  // Agent 的设置

  const changed = (settings: AgentSettings, change: AgentSettingsChange): AgentSettings => ({
    ...settings,
    defaultBackend: change.defaultBackend ?? settings.defaultBackend,
    permissions: change.permissions ?? settings.permissions,
    openToNetwork: change.openToNetwork ?? settings.openToNetwork,
    backends: settings.backends.map((backend) => (change.model !== undefined && backend.name === change.modelBackend ? { ...backend, model: change.model } : backend)),
  })

  // 执行层的安装与登录：Claude Code 的页面给出一个码要交回来，其余的在页面里输入这里显示的码

  let setup = new AbortController()
  let codeSubmitted = () => {}
  const setUp = async (backend: string, { signal }: AbortController) => {
    const step = async (progress: object) => {
      agent.set({ backendSetup: { backend, ...progress } })
      await pause(ROUND_TRIP, signal)
    }
    await step({})
    await step({ progress: 'Downloading 48.2 MB…' })
    const asksForCode = backend === 'claude'
    const page = { pageUrl: `https://example.com/login/${backend}`, pageCode: asksForCode ? '' : 'WXYZ-1234', asksForCode }
    const submitted = new Promise<void>((resolve) => {
      codeSubmitted = resolve
    })
    await step(page)
    await (asksForCode ? submitted : pause(6 * ROUND_TRIP, signal))
    if (signal.aborted) return
    const settings = state().settings!
    const usable = settings.backends.some(({ name, installed, login }) => name === settings.defaultBackend && installed && login !== BackendLogin.NONE)
    agent.set({
      backendSetup: undefined,
      settings: {
        ...settings,
        backends: settings.backends.map((one) => (one.name === backend ? { ...one, installed: true, login: BackendLogin.OWN } : one)),
        defaultBackend: usable ? settings.defaultBackend : backend,
      },
    })
  }

  // 个人记忆的授权

  const linkAgain = async (before: () => void = () => {}) => {
    if (state().status !== AgentStatus.CONNECTED) return { problem: { kind: AgentProblemKind.UNREACHABLE } }
    const { status, tools, error } = state().memory!
    agent.linkMemory({ status, tools, error, working: true })
    await pause(ROUND_TRIP, never)
    const problem = agent.takeRefusal()
    if (problem) {
      agent.linkMemory({ status, tools, error, problem })
      return { problem }
    }
    before()
    agent.linkMemory({ status: MemoryLinkStatus.CONNECTED, tools: 6, opensNetwork: false })
    return {}
  }

  const agentService: ServiceImpl<typeof AgentService> = {
    async *watchAgent(_, { signal }) {
      for await (const current of agent.state.watch(signal)) yield { state: current }
    },
    installAgent: () =>
      work(() => {
        agent.connected()
        agent.linkMemory({ status: MemoryLinkStatus.OFF })
      }),
    setAgentEnabled: ({ enabled }) => work(() => agent.set({ enabled, status: enabled ? AgentStatus.CONNECTED : AgentStatus.DISABLED, statusProblem: undefined })),
    forgetAgent: () =>
      work(() => {
        hub.accessGrants.replace(AGENT_PRINCIPAL, [])
        agent.grants = agent.grants.filter(({ principal }) => principal !== AGENT_PRINCIPAL)
        agent.become('none')
      }),
    async retryAgent() {
      agent.set({ status: AgentStatus.CONNECTING, statusProblem: undefined })
      await pause(ROUND_TRIP, never)
      agent.connected(state().place)
      agent.linkMemory({ status: MemoryLinkStatus.CONNECTED, tools: 6 })
      return {}
    },

    beginAgentPairing() {
      attempt.address = state().status === AgentStatus.NOT_SET_UP || state().local ? '' : OTHER_MACHINE.address
      pairing(AgentPairingStep.ADDRESS)
      return {}
    },
    async requestAgentPairing({ address: typed }) {
      if (state().pairing?.step !== AgentPairingStep.ADDRESS) return {}
      const address = typed.trim()
      attempt = { cancel: new AbortController(), address, codesLeft: 3, dropsConnection: hostOf(address) === FLAKY }
      if (!/^[\w.-]+(:\d+)?$/.test(address)) {
        pairing(AgentPairingStep.ADDRESS, { kind: AgentProblemKind.INVALID_ADDRESS })
        return {}
      }
      pairing(AgentPairingStep.REQUESTING)
      await pause(ROUND_TRIP, attempt.cancel.signal).catch(() => undefined)
      if (!attempt.cancel.signal.aborted && !failsAt(AgentPairingStep.REQUESTING)) pairing(AgentPairingStep.CODE)
      return {}
    },
    async submitAgentPairingCode({ code }) {
      if (state().pairing?.step !== AgentPairingStep.CODE) return {}
      pairing(AgentPairingStep.CHECKING)
      await check(code).catch(() => undefined)
      return {}
    },
    cancelAgentPairing() {
      attempt.cancel.abort()
      agent.set({ pairing: undefined })
      return {}
    },

    async changeAgentSettings({ change }) {
      const { settings, changing, status } = state()
      if (!change || !settings || changing) return { problem: { kind: AgentProblemKind.FAILED } }
      if (status !== AgentStatus.CONNECTED) return { problem: { kind: AgentProblemKind.UNREACHABLE } }
      agent.set({ changing: change, problem: undefined })
      await pause(ROUND_TRIP, never)
      const problem = agent.takeRefusal()
      const next = problem ? settings : changed(settings, change)
      agent.set({ changing: undefined, problem, settings: next, reachableAddresses: next.openToNetwork && state().local ? AGENT_ADDRESSES : [] })
      return { problem }
    },
    setUpBackend({ backend }) {
      if (state().backendSetup) return {}
      agent.set({ problem: undefined })
      setup = new AbortController()
      setUp(backend, setup).catch(() => undefined)
      return {}
    },
    submitBackendCode() {
      const problem = agent.takeRefusal()
      if (problem) agent.set({ problem })
      else codeSubmitted()
      return {}
    },
    cancelBackendSetup() {
      setup.abort()
      agent.set({ backendSetup: undefined })
      return {}
    },

    getMemoryAccess() {
      const former = hub.accessGrants.of('assistant')
      const usual = ['memory:general', 'memory:work', 'memory:goals', 'activity', 'observation'].map((scope) => ({ scope, level: PrivacyLevel.L1 }))
      return { ceilings: hub.accessGrants.of(AGENT_PRINCIPAL), suggestion: former.length > 0 ? former : usual }
    },
    applyMemoryAccess: ({ ceilings }) => linkAgain(() => hub.accessGrants.replace(AGENT_PRINCIPAL, ceilings)),
    reconnectMemory: () => linkAgain(),
  }

  const deviceControlService: Partial<ServiceImpl<typeof DeviceControlService>> = {
    getDeviceControl() {
      const { deviceControl } = world.node.value
      const here = deviceControl.state === DeviceControlState.READY ? [{ deviceId: 'mock-device', capabilities: agent.capabilities }] : []
      return { attached: [...here, ...agent.attached], grants: agent.grants }
    },
    setDeviceGrant({ grant }) {
      if (!grant) throw new ConnectError('nothing to grant', Code.InvalidArgument)
      const { principal, deviceId, capability, mode } = grant
      const canView = agent.grants.some((one) => one.principal === principal && one.deviceId === deviceId && one.capability === DeviceCapability.VIEW)
      if (capability === DeviceCapability.COMMAND && mode === DeviceGrantMode.ALLOW) throw new ConnectError('commands always ask', Code.InvalidArgument)
      if (capability === DeviceCapability.INPUT && mode !== DeviceGrantMode.UNSPECIFIED && !canView) throw new ConnectError('input needs view', Code.InvalidArgument)
      agent.setGrant(grant)
      return {}
    },
  }

  return { agentService, deviceControlService }
}
