/** 这台设备用哪一个 Hub：接不接受其他设备、加入另一台设备上的 Hub、换 Hub 时留下的记录。 */
import type { MessageInitShape } from '@bufbuild/protobuf'
import { Code, ConnectError, type ServiceImpl } from '@connectrpc/connect'
import { ChangeHubAddressError, type DeviceService, JoinError, type JoinStateSchema, JoinStep } from '@/gen/amai/node/v1/devices_pb'
import { Cell } from '../cell'
import { stamp } from '../records'
import type { MockWorld } from '../world'
import { PAIRING_CODE, pause } from './hub'

type JoinChange = Omit<Extract<MessageInitShape<typeof JoinStateSchema>, { $typeName?: never }>, '$typeName'>

const DAY = 86_400_000
/** 与另一台设备来回一次的时间。测试里不用真的等。 */
const ROUND_TRIP = import.meta.env.MODE === 'test' ? 40 : 600
const PORT = 7419
const OTHER_HUB = { name: 'Demo Hub', address: `192.0.2.10:${PORT}` }

/** 输入这些主机名（后面可以跟域名，例如 `denied.local`）时，走到哪一步、为什么失败。其余的地址都能配对。 */
const FAILURES: Partial<Record<string, { at: JoinStep; error: JoinError }>> = {
  unreachable: { at: JoinStep.REQUESTING, error: JoinError.UNREACHABLE },
  busy: { at: JoinStep.REQUESTING, error: JoinError.TOO_MANY_REQUESTS },
  outdated: { at: JoinStep.REQUESTING, error: JoinError.HUB_TOO_OLD },
  denied: { at: JoinStep.WAITING, error: JoinError.DENIED },
  expired: { at: JoinStep.WAITING, error: JoinError.EXPIRED },
  impostor: { at: JoinStep.CHECKING, error: JoinError.NOT_VERIFIED },
  keychain: { at: JoinStep.CHECKING, error: JoinError.SECRET_STORE },
  broken: { at: JoinStep.CHECKING, error: JoinError.FAILED },
}
/** 第一次核对验证码时网络断了一下，再试就好。 */
const FLAKY = 'flaky'

const hostOf = (address: string) => address.split(/[.:]/)[0] ?? ''
const isAddress = (address: string) => /^[\w.-]+(:\d+)?$/.test(address)

export function deviceServices(world: MockWorld) {
  const { node, options } = world
  const now = options.now.getTime()

  /** 配对过的 Hub，不一定在用。 */
  let known = node.value.remote ? OTHER_HUB : undefined

  // 加入另一台设备上的 Hub。与 Node 一样同时只进行一次，每一步由状态给出。

  const idle = (): JoinChange => ({ step: JoinStep.UNSPECIFIED, address: known?.address ?? '', knownHubName: node.value.remote ? '' : (known?.name ?? '') })
  const join = new Cell<JoinChange>(idle())
  const update = (next: JoinChange) => join.set({ ...join.value, error: JoinError.UNSPECIFIED, attemptsLeft: 0, ...next })
  let attempt = { cancel: new AbortController(), address: '', codesLeft: 0, dropsConnection: false }

  /** 这一步失败时回到输入地址。 */
  const failsAt = (step: JoinStep): boolean => {
    const failure = FAILURES[hostOf(attempt.address)]
    if (failure?.at !== step) return false
    update({ step: JoinStep.UNSPECIFIED, error: failure.error })
    return true
  }
  const request = async ({ cancel: { signal } }: typeof attempt) => {
    await pause(ROUND_TRIP, signal)
    if (failsAt(JoinStep.REQUESTING)) return
    update({ step: JoinStep.WAITING, hubName: OTHER_HUB.name })
    await pause(3 * ROUND_TRIP, signal)
    if (!failsAt(JoinStep.WAITING)) update({ step: JoinStep.CODE })
  }
  const check = async (code: string) => {
    await pause(ROUND_TRIP, attempt.cancel.signal)
    if (attempt.dropsConnection) {
      attempt.dropsConnection = false
      update({ step: JoinStep.CODE, error: JoinError.UNREACHABLE })
    } else if (code.replace(/[\s-]/g, '').toUpperCase() !== PAIRING_CODE.replace('-', '')) {
      attempt.codesLeft -= 1
      if (attempt.codesLeft > 0) update({ step: JoinStep.CODE, error: JoinError.WRONG_CODE, attemptsLeft: attempt.codesLeft })
      else update({ step: JoinStep.UNSPECIFIED, error: JoinError.TOO_MANY_WRONG_CODES })
    } else if (!failsAt(JoinStep.CHECKING)) {
      known = { name: OTHER_HUB.name, address: attempt.address }
      update({ step: JoinStep.DONE })
    }
  }

  /** 应用重新启动，换成另一边的 Hub。 */
  const restart = (remote: boolean) => {
    world.opened.push('relaunch')
    node.set({ ...node.value, remote })
    join.set(idle())
  }

  // 其他设备能不能连接

  const network = { enabled: false, host: '' }
  const networks = ['192.0.2.10', '198.51.100.7']
  const access = () => ({
    managesHub: !node.value.remote,
    ...network,
    networks,
    listening: network.enabled ? `${network.host || '[::]'}:${PORT}` : '',
    reachableAddresses: (network.host ? [network.host] : [...networks, 'demo-mac.local']).map((host) => `${host}:${PORT}`),
  })

  // 换 Hub 时留下的记录：连着自己的 Hub 时不提供恢复

  let setAside =
    options.scale === 'empty'
      ? []
      : [
          { id: 'set-aside-1', count: 1284n, oldestTime: stamp(now - 5 * DAY), newestTime: stamp(now - 3 * DAY), sameHub: true, bytes: 214_748_364n },
          { id: 'set-aside-2', count: 37n, oldestTime: stamp(now - 40 * DAY), newestTime: stamp(now - 40 * DAY + 45 * 60_000), sameHub: false, bytes: 5_242_880n },
        ]

  const deviceService: ServiceImpl<typeof DeviceService> = {
    getNetworkAccess: () => ({ access: access() }),
    setNetworkAccess({ enabled = network.enabled, host = network.host }) {
      Object.assign(network, { enabled, host })
      return { access: access() }
    },
    dismissPairingRequest({ requestId }) {
      world.opened.push(`dismissed:${requestId}`)
      return {}
    },
    locateAgent: ({ principal }) => ({ onAnotherDevice: principal.includes('laptop') }),
    async *watchJoin(_, { signal }) {
      for await (const state of join.watch(signal)) yield { state }
    },
    startJoin({ address: typed }) {
      if (join.value.step !== JoinStep.UNSPECIFIED) return {}
      const address = typed.trim()
      update({ step: JoinStep.REQUESTING, address, hubName: '' })
      if (!isAddress(address)) {
        update({ step: JoinStep.UNSPECIFIED, error: JoinError.INVALID_ADDRESS })
        return {}
      }
      attempt = { cancel: new AbortController(), address, codesLeft: 3, dropsConnection: hostOf(address) === FLAKY }
      request(attempt).catch(() => undefined)
      return {}
    },
    submitJoinCode({ code }) {
      if (join.value.step !== JoinStep.CODE) return {}
      update({ step: JoinStep.CHECKING })
      check(code).catch(() => undefined)
      return {}
    },
    // 正在核对时不能放弃：对方可能已经登记了这台设备。
    cancelJoin() {
      if (join.value.step === JoinStep.CHECKING) return {}
      attempt.cancel.abort()
      join.set(idle())
      return {}
    },
    switchHub({ remote }) {
      if (remote && !known) throw new ConnectError('no remote hub is known', Code.FailedPrecondition)
      restart(remote)
      return {}
    },
    async changeHubAddress({ address: typed }, { signal }) {
      const address = typed.trim()
      if (!isAddress(address)) return { error: ChangeHubAddressError.INVALID_ADDRESS }
      await pause(ROUND_TRIP, signal)
      if (hostOf(address) === 'unreachable') return { error: ChangeHubAddressError.UNREACHABLE }
      if (hostOf(address) === 'impostor') return { error: ChangeHubAddressError.DIFFERENT_HUB }
      known = { name: OTHER_HUB.name, address }
      restart(true)
      return {}
    },
    listSetAsideRecords: () => ({ items: node.value.remote ? setAside : [] }),
    async recoverSetAsideRecords({ id }, { signal }) {
      await pause(2 * ROUND_TRIP, signal)
      const recovered = setAside.find((item) => item.id === id)?.count ?? 0n
      setAside = setAside.filter((item) => item.id !== id)
      return { recovered, complete: true }
    },
    discardSetAsideRecords({ id }) {
      setAside = setAside.filter((item) => item.id !== id)
      return {}
    },
  }

  return {
    deviceService,
    /** 正在用的远程 Hub。 */
    remoteHub: () => (node.value.remote ? (known ?? OTHER_HUB) : { name: '', address: '' }),
    /** 用户点了"重新启动"：配对完成之后换到那个 Hub。 */
    relaunch: () => restart(node.value.remote || join.value.step === JoinStep.DONE),
  }
}
