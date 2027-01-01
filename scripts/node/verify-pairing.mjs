#!/usr/bin/env node
//
// 两份打好的应用真的配对一次：一份允许其他设备连接，另一份连过来、改用它的 Hub，再换回自己的，最后被移除。弹出的确认窗口、验证码、
// 存在系统里的密钥、加密的连接、换 Hub 之后的重新启动都是真的。macOS 与 Windows 通用。
//
// 只用测试实例，全程暂停（用法与要求同 verify-instance.mjs）。两份在同一台机器上，只在回环地址上监听，不向网络开放任何东西。
//   scripts/node/verify-pairing.mjs <允许连接的应用> <连过来的应用>
//
import { existsSync } from 'node:fs'
import { resolve } from 'node:path'

import { Installation } from './installation.mjs'
import { InstanceClient, contract } from './instance-client.mjs'
import { check, fail, finish, same, sleep, step, until } from './report.mjs'

const { DeviceService, JoinError, JoinStep } = await contract('amai/node/v1/devices_pb')
const { HubPhase, NodeService, RecordingState } = await contract('amai/node/v1/node_pb')
const { NoteService } = await contract('amai/v1/note_pb')
const { PairingService, PairingState } = await contract('amai/v1/pairing_pb')
const { PrivacyLevel } = await contract('amai/v1/common_pb')

const scope = { scope: { case: 'category', value: 'general' } }

/** 一台设备：一份应用与从外面使用它的办法。 */
class Device {
  constructor(path) {
    this.installed = new Installation(resolve(path))
    const { isTest, data, name } = this.installed
    if (!isTest || existsSync(data)) {
      console.error(isTest ? `✗ ${data} already exists; remove what an earlier check left behind first` : `✗ ${name} is not a test instance`)
      process.exit(2)
    }
  }

  async start() {
    this.installed.forgetPreferences()
    this.app = new InstanceClient(this.installed.data)
    this.node = this.app.client(NodeService)
    this.devices = this.app.client(DeviceService)
    this.pairing = this.app.client(PairingService)
    this.installed.launch('--background')
    await this.app.look()
    await this.app.setUpPaused()
  }

  write(body) {
    return this.app.client(NoteService).createNote({ scope, body, privacyLevel: PrivacyLevel.L0 })
  }

  async notes() {
    return (await this.app.client(NoteService).listNotes({ scope })).notes.map(({ body }) => body).sort()
  }

  async status() {
    return (await this.node.getStatus({})).status
  }

  async joining() {
    for await (const { state } of this.devices.watchJoin({})) return state
  }

  /** 做一件会让它重新启动的事，等新的进程连上 Hub。 */
  async restarts(change) {
    const old = this.installed.running()
    await change()
    const isNew = () => {
      const now = this.installed.running('Amai')
      return now.length === 1 && !this.installed.running().some((pid) => old.includes(pid))
    }
    if (!(await until(isNew, 40_000))) throw new Error(`${this.installed.name} did not restart`)
    return this.app.connected()
  }

  async shows(page) {
    return (await this.app.look()).windows.some((window) => window.page === page && window.visible && window.content?.text > 0)
  }

  async quit() {
    if (this.app && this.installed.running('Amai').length > 0) await this.app.quit().catch(() => {})
    await until(() => this.installed.running().length === 0, 40_000)
  }
}

const [first, second] = process.argv.slice(2)
if (process.argv.length !== 4) {
  console.error('usage: verify-pairing.mjs <the app that accepts others> <the app that joins>')
  process.exit(2)
}
const home = new Device(first)
const laptop = new Device(second)

/** 在 `home` 上允许，把验证码输入 `laptop`。 */
async function pair(address) {
  await laptop.devices.startJoin({ address })
  check(await until(async () => (await laptop.joining()).step === JoinStep.WAITING), 'it asks, and waits for an answer')
  check(await until(() => home.shows('pairing')), 'the other one opens the window that asks')
  // 左右的次序随系统，允许的那个写在后面。
  await home.app.press('pairing', 'footer button:last-of-type')
  const requests = async (state) => (await home.pairing.listPairingRequests({})).requests.find((request) => request.state === state)
  check(await until(() => requests(PairingState.APPROVED)), 'allowing it there works')
  // 验证码显示在那个窗口里，从外面读不到：再要一个新的。
  const { code } = await home.pairing.approvePairingRequest({ requestId: (await requests(PairingState.APPROVED)).requestId })
  check(await until(async () => (await laptop.joining()).step === JoinStep.CODE), 'it asks for the code')
  await laptop.devices.submitJoinCode({ code })
  const joined = await until(async () => (await laptop.joining()).step === JoinStep.DONE)
  check(joined, 'the two are paired', JoinError[(await laptop.joining()).error])
  // 说完结果，按一下就关掉。窗口关得快时，「按到了」的答复回不来。
  const isGone = async () => !(await home.shows('pairing'))
  check(await until(async () => (await home.app.press('pairing', 'main > button').then(() => true, () => false)) || isGone()), 'the result can be put away')
  check(await until(isGone), 'the window goes away')
}

async function usesTheOther(status, address) {
  same('it uses the other Hub', [status.hub.remote, status.hub.address], [true, address])
  check(status.recording.state === RecordingState.PAUSED && !status.onboardingRequired, 'it is still set up and paused', RecordingState[status.recording.state])
  same('its own Hub does not run', laptop.installed.running('amai-hub'), [])
}

try {
  step('two devices, each with its own Hub')
  await home.start()
  await laptop.start()
  await home.write('Written at home.')
  await laptop.write('Written on the laptop.')
  same('each has only its own note', [await home.notes(), await laptop.notes()], [['Written at home.'], ['Written on the laptop.']])

  step('pairing')
  await home.devices.setNetworkAccess({ enabled: true, host: '127.0.0.1' })
  let address
  await until(async () => (address = (await home.devices.getNetworkAccess({})).access.listening))
  check(/^127\.0\.0\.1:\d+$/.test(address), 'the Hub listens on this machine only', address)
  await pair(address)

  step('after the restart')
  await usesTheOther(await laptop.restarts(() => laptop.node.relaunch({})), address)
  same('it shows what is there', await laptop.notes(), ['Written at home.'])
  await laptop.write('Written there from the laptop.')
  same('what it writes is there', await home.notes(), ['Written at home.', 'Written there from the laptop.'])
  await laptop.app.open('main')
  check(await until(() => laptop.shows('main')), 'its main window shows its content')

  step('back to its own Hub, and to the other again')
  const status = await laptop.restarts(() => laptop.devices.switchHub({ remote: false }))
  same('it uses its own Hub, with what was in it', [status.hub.remote, await laptop.notes()], [false, ['Written on the laptop.']])
  await usesTheOther(await laptop.restarts(() => laptop.devices.switchHub({ remote: true })), address)

  step('being removed')
  const { devices } = await home.pairing.listDevices({})
  const others = devices.filter(({ isCaller, isHub, revokedAt }) => !isCaller && !isHub && !revokedAt)
  check(others.length === 1, 'the other one lists it', `${others.length} devices`)
  await home.pairing.revokeDevice({ deviceId: others[0].id })
  let phase
  const isOut = async () => (phase = (await laptop.status()).hub.phase) === HubPhase.NEEDS_PAIRING
  check(await until(isOut, 40_000), 'it is no longer let in, and says so', HubPhase[phase])
  check(!(await home.shows('pairing')), 'the other one is not asked again')

  step('quitting')
  await laptop.quit()
  await home.quit()
  same('nothing is left', [...home.installed.running(), ...laptop.installed.running()], [])
} catch (error) {
  fail(error.message)
} finally {
  for (const device of [laptop, home]) await device.quit()
  await sleep(500)
  for (const { installed } of [laptop, home]) installed.erase()
}
finish('two devices share one Hub')
