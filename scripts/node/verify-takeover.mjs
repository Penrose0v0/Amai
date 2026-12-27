#!/usr/bin/env node
//
// 检查新的应用能原地接手 Swift 版的安装，也能换回去：数据、没有送出的记录、设备的身份、偏好与配置、导出的文件，以及用着的
// Amai Agent 与设备操控的开关。只在 macOS 上。
//
// 两份用同一个测试身份（com.amai.app.test-takeover），轮流放在同一个位置，像升级那样换掉文件：
//
//   1. Swift 版从 v0.3 的库升级，收下合成的记录；再在 Hub 停住的时候收下一批，带着没有送出的退出。
//   2. 换成新的应用：不再引导、保持暂停，设置都在，0.3 存在钥匙串里的 API Key 交给了 Hub，没有送出的全部送达。改几项设置，写一条
//      笔记，再留下一批没有送出的。
//   3. 换回 Swift 版：新的应用改过的都认得，没有送出的也全部送达。它的 Hub 认得的 L4 规则比新的应用旧时（更早的版本）不收
//      这些，留在设备上，不丢。
//   4. 再换成新的应用：全部送达。
//
// Swift 版附带 Amai Agent 时（0.6 起），助手也跟着换来换去，不调用模型：
//
//   1. Swift 版装上 Agent（测试身份自己的数据目录、端口与 launchd 服务），授权它读取记忆，允许操作这台设备。
//   2. 新的应用接着用同一个，授权都在；再移除它，与「另一台机器」上的一个配对（这台上的另一个，经 TLS），关掉设备操控。
//   3. Swift 版用新的应用保存的令牌连上，设备操控是关着的；重新配对一次，再打开设备操控。
//   4. 新的应用用 Swift 版保存的令牌连上。
//
// 送达了什么逐条与 amai-node-probe 算出的比对。全程暂停，两份都没有屏幕录制的授权；数据是冻结的 v0.3 合成库与合成的批次。
// 没有检查的：换了应用之后系统的授权还在不在（要有人在系统设置里点），这里只核对系统认授权用的签名要求相同。
//
// 用法（先在 src/node/ui 里 npm ci）：
//   export AMAI_AGENT_SOURCE=<amai-agent 的检出>                               # 两份都附带 Amai Agent
//   scripts/node/takeover/bundle-swift.sh                                      # .build/node-test/swift/Amai Test takeover.app
//   AMAI_VARIANT=test-takeover scripts/node/bundle-macos.sh release            # .build/node-test/Amai Test takeover.app
//   (cd src/node && cargo build -p amai-node-probe)
//   scripts/node/verify-takeover.mjs <Swift 版> <新的应用> --probe <amai-node-probe> [--keep]
//
import { execFileSync, spawn, spawnSync } from 'node:child_process'
import { existsSync, mkdirSync, mkdtempSync, readFileSync, renameSync, rmSync, symlinkSync, writeFileSync } from 'node:fs'
import { createServer } from 'node:net'
import { homedir, tmpdir } from 'node:os'
import { join, resolve } from 'node:path'
import { DatabaseSync } from 'node:sqlite'
import { parseArgs } from 'node:util'

import { Installation } from './installation.mjs'
import { InstanceClient, contract } from './instance-client.mjs'
import { check, fail, finish, same, sleep, step, until } from './report.mjs'
import { addLibrary, addRecords, expectedRecords } from './synthetic.mjs'

const { positionals, values: options } = parseArgs({
  allowPositionals: true,
  options: { probe: { type: 'string' }, keep: { type: 'boolean' } },
})
if (positionals.length !== 2 || !options.probe) {
  console.error('usage: verify-takeover.mjs <Swift app> <new app> --probe <amai-node-probe> [--keep]')
  process.exit(2)
}

const { InterfaceLanguage, NodeService, RecordingState } = await contract('amai/node/v1/node_pb')
const { AgentPairingStep, AgentService, AgentStatus, MemoryLinkStatus } = await contract('amai/node/v1/agent_pb')
const { AssistantService } = await contract('amai/node/v1/assistant_pb')
const { ExportService } = await contract('amai/node/v1/export_pb')
const { NoteService } = await contract('amai/v1/note_pb')
const { DeviceControlService } = await contract('amai/v1/device_control_pb')
const { SecretName, SettingsService } = await contract('amai/v1/settings_pb')
const { PrivacyLevel } = await contract('amai/v1/common_pb')

const [swift, rust] = positionals.map((path) => new Installation(resolve(path)))
const IDENTIFIER = 'com.amai.app.test-takeover'
if (swift.identifier !== IDENTIFIER || rust.identifier !== IDENTIFIER) {
  console.error(`✗ both apps have to be packaged as ${IDENTIFIER}`)
  process.exit(2)
}
const { data } = rust
if (existsSync(data)) {
  console.error(`✗ ${data} already exists; remove what an earlier check left behind first`)
  process.exit(2)
}

const work = mkdtempSync(join(tmpdir(), 'amai-takeover-'))
const control = join(work, 'control')
const exported = join(work, 'export')
const place = join(work, 'Amai Test takeover.app')
for (const directory of [control, exported]) mkdirSync(directory)
const probe = resolve(options.probe)

// 两次合成的记录，都晚于冻结的库（2026-12-17）。`A` 由 Swift 版收下，`B` 由新的应用收下。
const A = { tag: 'A', base: Date.UTC(2026, 11, 18) / 1000, images: 5 }
const B = { tag: 'B', base: Date.UTC(2026, 11, 19) / 1000, images: 5 }
const DELIVERED = 30
const WITHHELD = 60
const LATER = 24
const NOTE = 'A note written by the new app.'
const API_KEY = 'synthetic-key-of-0.3-7Q4M'
/** 0.3 在钥匙串里的条目：包标识后面加提供商的名字。 */
const CREDENTIAL = `${IDENTIFIER}.anthropic`
const HANDED_OVER = 'amai.hostSecretsImportedFor'

/** Hub 认得第几版 L4 规则。 */
const rulesOf = ({ programs }) => Number(/L4 rules rules-(\d+)/.exec(execFileSync(join(programs, 'amai-hub'), ['version'], { encoding: 'utf8' }))[1])
const isOlderHub = rulesOf(swift) < rulesOf(rust)

/** 两份都附带 Amai Agent 时才核对助手。 */
const hasAgent = [swift, rust].every(({ programs }) => existsSync(join(programs, 'amai-agent')))

let installed

// MARK: 四个阶段

/** 系统按这个要求认出授权给了谁：相同时，换了文件之后授权还在。 */
function requirements() {
  step('the two packages')
  const requirement = ({ path }) => execFileSync('codesign', ['-d', '-r-', path], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] })
  same('they meet the same signing requirement', requirement(rust), requirement(swift))
}

/** Swift 版：升级 v0.3 的库，收下记录，带着没有送出的退出。返回它在 Hub 上的标识。 */
async function prepare() {
  step(`the Swift app ${swift.version}, with data from 0.3`)
  rust.forgetPreferences()
  const library = new DatabaseSync(addLibrary(rust), { readOnly: true })
  for (const table of OLD_TABLES) old[table] = library.prepare(`SELECT COUNT(*) AS n FROM ${table}`).get().n
  library.close()
  writeFileSync(join(data, 'config.json'), JSON.stringify(CONFIGURATION, null, 2))
  for (const [key, ...value] of PREFERENCES) execFileSync('defaults', ['write', IDENTIFIER, key, ...value])
  install(swift)
  const app = new SwiftApp()
  const status = await app.launch()
  // 先确认它自己认得：下面比较的是同一份设置。
  same('it reads the settings', settingsOf(status), ['⌃⌥T', 'ja', 20, 1, false])
  const device = status.devices.find(({ caller }) => caller)?.id
  check(device, 'it is known to its Hub')

  await app.capture(A, 1, DELIVERED)
  await delivered(device, [[A, DELIVERED]])
  if (hasAgent) await useAgent(app)
  const report = await app.ask('export', { directory: exported })
  check(report.written.length > 0 && report.conflicts.length === 0, `it exported ${report.written.length} files`, JSON.stringify(report))
  keychain('delete-generic-password')
  same('it stored an API key as 0.3 did', await app.ask('credential', { service: CREDENTIAL, value: API_KEY }), 0)

  const [hub] = installed.running('amai-hub')
  process.kill(hub, 'SIGSTOP')
  await app.capture(A, DELIVERED + 1, WITHHELD)
  await app.tell('quit')
  // 上传已经停下，再让 Hub 接着走：它可能还收下了路上的一批，Swift 版没有等到回答。
  await sleep(1500)
  process.kill(hub, 'SIGCONT')
  await gone()
  // 它升级 0.3 的库时已经看过一次钥匙串，那时还没有这个条目。忘掉这件事，就像从 0.3 直接换成了新的应用。
  execFileSync('defaults', ['delete', IDENTIFIER, HANDED_OVER])
  const { batches, images } = waiting()
  check(batches > 0 && images > 0, `it quit with ${batches} batches and ${images} images not sent`)
  return device
}

/** 新的应用接手，改几项设置，再留下一些没有送出的。 */
async function takeOver(device) {
  step(`the new app ${rust.version} takes over`)
  install(rust)
  const app = new InstanceClient(data)
  // 手动导出的那个文件夹。Swift 版的导出是按它解析之后的位置记的。
  symlinkSync(exported, app.folder)
  const node = app.client(NodeService)
  installed.launch()
  const status = await app.connected()
  check(!status.onboardingRequired && status.recording.state === RecordingState.PAUSED, 'it is set up and paused', RecordingState[status.recording.state])
  same('it is the same device', status.deviceId, device)
  const { preferences } = await node.getPreferences({})
  same('the language, the hot key and the folders are kept', [preferences.interfaceLanguage, preferences.locale, preferences.chatHotKey.title, preferences.memoryFolder, preferences.dataFolder],
    [InterfaceLanguage.JA, 'ja', '⌃⌥T', join(homedir(), '.amai-test-takeover/memory'), data])
  const perception = await node.getPerceptionSettings({})
  same('what it may record is kept',
    [perception.intervalSeconds, perception.spoolMaxAgeSeconds, Number(perception.spoolMaxBytes), perception.excludedApps, perception.excludesPrivateWindows, perception.excludedWindows.map(({ titleContains }) => titleContains)],
    [20, 86_400, 1 << 30, ['com.example.takeover'], false, ['Synthetic secret']])
  const isHandedOver = ({ name, isSet, masked }) => name === SecretName.ANTHROPIC_API_KEY && isSet && masked.endsWith(API_KEY.slice(-4))
  check(await until(async () => (await app.client(SettingsService).listSecrets({})).secrets.some(isHandedOver)), 'the Hub has the API key of 0.3')
  const isRemembered = () => spawnSync('defaults', ['read', IDENTIFIER, HANDED_OVER], { stdio: 'ignore' }).status === 0
  check(await until(isRemembered) && keychain('find-generic-password'), 'it stays in the keychain, and is not handed over again')
  const assistant = app.client(AssistantService)
  const panel = await first(assistant.watchPanel({}))
  check(panel.state.pinned && panel.state.attachScreen, "the assistant's options are kept")
  await app.open('assistant')
  let size
  await until(async () => (size = (await app.look()).windows.find(({ page, visible }) => page === 'assistant' && visible)?.content?.size))
  same('its panel has the size it had', size, PANEL)
  await app.open('assistant')

  if (hasAgent) await changeAgent(app)
  await delivered(device, [[A, WITHHELD]])
  const files = await exportAll(app)
  check(files.conflicts.length === 0 && files.unchanged > 0, `exporting again leaves the ${files.unchanged} files that did not change`, JSON.stringify(files))

  const scope = { scope: { case: 'category', value: 'general' } }
  await app.client(NoteService).createNote({ scope, body: NOTE, privacyLevel: PrivacyLevel.L0 })
  const hotKey = preferences.hotKeyPresets.find(({ title }) => title === '⌃⌥E')
  await node.updatePreferences({ interfaceLanguage: InterfaceLanguage.EN, chatHotKey: hotKey.id })
  await assistant.setPanelOptions({ pinned: false })
  const changed = await exportAll(app)
  check(changed.written > 0 && changed.conflicts.length === 0, 'the note was exported', JSON.stringify(changed))
  await app.quit()
  await gone()

  addRecords(rust, probe, B, LATER)
  const { batches, images } = waiting()
  check(batches === LATER && images > 0, `${batches} batches and ${images} images are not sent`)
}

/** 换回 Swift 版。 */
async function goBack(device) {
  step('back to the Swift app')
  install(swift)
  const app = new SwiftApp()
  const status = await app.launch()
  check(!status.onboarding && status.capture.state !== 'running' && preference('amai.captureIntent') === 'paused', 'it is set up and paused', JSON.stringify(status.capture))
  same('it is the same device', status.devices.find(({ caller }) => caller)?.id, device)
  same('it has the settings the new app changed, and the others', settingsOf(status), ['⌃⌥E', 'en', 20, 1, false])
  same('and the option of the panel', preference('Amai.ChatWindow.Pinned'), '0')
  if (isOlderHub) {
    const areKept = await until(() => waiting().refused === LATER)
    check(areKept && waiting().lost === 0, `its Hub does not know the rules of the new app: the ${LATER} batches stay on the device`, JSON.stringify(waiting()))
  } else await delivered(device, [[A, WITHHELD], [B, LATER]])
  if (hasAgent) await pairAgain(app)
  const report = await app.ask('export', { directory: exported })
  check(report.conflicts.length === 0 && report.unchanged.length > 0, `the files the new app exported are no conflicts`, JSON.stringify(report))
  await app.tell('quit')
  await gone()
}

/** 再换成新的应用。 */
async function takeOverAgain(device) {
  step('the new app again')
  if (isOlderHub) {
    // 旧的 Hub 请设备一小时后再试：当作已经过去了。
    const outbox = new DatabaseSync(join(data, 'outbox/outbox.sqlite'))
    outbox.exec("UPDATE record SET next_attempt = 0 WHERE last_reason = 'host_upgrade_required'")
    outbox.close()
  }
  install(rust)
  const app = new InstanceClient(data)
  installed.launch()
  const status = await app.connected()
  check(!status.onboardingRequired && status.recording.state === RecordingState.PAUSED, 'it is set up and paused', RecordingState[status.recording.state])
  same('it is the same device', status.deviceId, device)
  await delivered(device, [[A, WITHHELD], [B, LATER]])
  if (hasAgent) {
    const agent = await agentOf(app, ({ status }) => status === AgentStatus.CONNECTED)
    same('it reaches the agent with the token the Swift app saved', [AgentStatus[agent.status], agent.local, agent.enabled], ['CONNECTED', false, true])
    check((await app.client(NodeService).getStatus({})).status.deviceControl.allowed, 'this device may be operated again')
  }
  await app.quit()
  await gone()
}

// MARK: Amai Agent

const SCOPES = { 'memory:general': 1, activity: 2 }
const PRINCIPAL = 'external:mcp:amai-agent'

/** Swift 版：装上 Agent，授权它读取记忆与看这台设备的屏幕，允许操作这台设备。 */
async function useAgent(app) {
  same('it installs Amai Agent', await app.ask('agent-install'), '')
  await app.until('the agent to answer', ({ agent }) => agent.status === 'connected')
  same('it lets the agent read memory', await app.ask('access', { scopes: SCOPES }), '')
  const { access } = await app.until('the agent to reach the Hub', ({ access }) => access.link.startsWith('connected'))
  same('with the levels that were chosen', access.scopes, SCOPES)
  await app.ask('device-control', { on: 1 })
  const { devices } = await app.until('the device to accept operations', ({ device_control: control }) => control.allowed && control.node === 'attached')
  same('it lets the agent see the screen', await app.ask('device-grant', { device: devices.find(({ caller }) => caller).id, capability: 'view', mode: 'ask' }), '')
}

/** 新的应用：接着用同一个 Agent；换成另一台机器上的，关掉设备操控。 */
async function changeAgent(app) {
  const agents = app.client(AgentService)
  const node = app.client(NodeService)
  const isReady = ({ status, memory }) => status === AgentStatus.CONNECTED && memory.status === MemoryLinkStatus.CONNECTED
  const local = await agentOf(app, isReady)
  same('it uses the agent of the Swift app, which reaches the Hub', [AgentStatus[local.status], local.local, local.enabled, MemoryLinkStatus[local.memory.status]],
    ['CONNECTED', true, true, 'CONNECTED'])
  const { ceilings } = await agents.getMemoryAccess({})
  same('it may read what was chosen', Object.fromEntries(ceilings.map(({ scope, level }) => [scope, level - PrivacyLevel.L0])), SCOPES)
  check((await node.getStatus({})).status.deviceControl.allowed, 'this device may be operated')
  const grantsOf = async () => (await app.client(DeviceControlService).getDeviceControl({})).grants.filter(({ principal }) => principal === PRINCIPAL).length
  same('and the agent may see the screen', await grantsOf(), 1)

  await agents.forgetAgent({})
  const program = join(rust.agentHome, 'bin/amai-agent')
  const isStopped = () => !execFileSync('ps', ['-axo', 'comm='], { encoding: 'utf8' }).includes(program)
  check(await until(isStopped) && existsSync(join(rust.agentHome, 'state')), 'removing it stops its service and keeps its data')
  same('and takes back what it may do', [(await agents.getMemoryAccess({})).ceilings.length, await grantsOf()], [0, 0])

  await agents.beginAgentPairing({})
  await agents.requestAgentPairing({ address: elsewhere.address })
  const { pairing } = await agentOf(app, ({ pairing }) => pairing?.step === AgentPairingStep.CODE)
  same('the agent elsewhere shows a code', AgentPairingStep[pairing?.step], 'CODE')
  await agents.submitAgentPairingCode({ code: await elsewhere.code() })
  const remote = await agentOf(app, ({ status, local }) => status === AgentStatus.CONNECTED && !local)
  same('the code connects to it', [AgentStatus[remote.status], remote.local], ['CONNECTED', false])
  await node.setDeviceControl({ allowed: false })
}

/** Swift 版：用新的应用保存的令牌连上，重新配对一次。 */
async function pairAgain(app) {
  const { device_control: control } = await app.until('the agent the new app was paired with', ({ agent }) => agent.status === 'connected')
  check(!control.allowed, 'it reaches the agent with the token the new app saved, and this device may not be operated')
  await app.ask('agent-pair', { address: elsewhere.address })
  await app.until('the code field', ({ agent }) => agent.pairing === 'code')
  await app.ask('agent-code', { code: await elsewhere.code() })
  const { agent } = await app.until('the agent again', ({ agent }) => agent.pairing === '' && agent.status === 'connected')
  same('it pairs again', agent.pairing_problem, '')
  await app.ask('device-control', { on: 1 })
}

/** 新的应用里 Agent 的状态：等到它满足 `holds`，或者等得太久。 */
async function agentOf(app, holds) {
  let state
  await until(async () => holds((state = (await first(app.client(AgentService).watchAgent({}))).state)), 30_000)
  return state
}

/** 「另一台机器」上的 Agent：在这台机器上，有自己的数据目录，经 TLS 才连得到。 */
class Elsewhere {
  #home = join(work, 'elsewhere')
  #running

  async start() {
    const [port, remote] = await Promise.all([freePort(), freePort()])
    this.port = port
    this.address = `127.0.0.1:${remote}`
    mkdirSync(this.#home)
    writeFileSync(join(this.#home, 'config.toml'), `[server]\nlisten = "127.0.0.1:${port}"\nremote = "${this.address}"\n`)
    this.#running = spawn(join(rust.programs, 'amai-agent'), ['--home', this.#home, 'serve'], { stdio: 'ignore' })
    if (!(await until(() => this.#get('/v1/settings').then(Boolean, () => false)))) throw new Error('the agent elsewhere did not start')
  }

  /** 它显示给用户的验证码。 */
  async code() {
    return (await this.#get('/v1/pairing')).at(-1).code
  }

  async stop() {
    if (!this.#running) return
    this.#running.kill('SIGTERM')
    if (!(await until(() => this.#running.exitCode !== null))) this.#running.kill('SIGKILL')
  }

  async #get(path) {
    const token = readFileSync(join(this.#home, 'credentials/api-token'), 'utf8').trim()
    const response = await fetch(`http://127.0.0.1:${this.port}${path}`, { headers: { Authorization: `Bearer ${token}` } })
    if (!response.ok) throw new Error(`the agent elsewhere answered ${response.status}`)
    return response.json()
  }
}
const elsewhere = new Elsewhere()

const freePort = () =>
  new Promise((resolve, reject) => {
    const server = createServer().on('error', reject)
    server.listen(0, '127.0.0.1', () => {
      const { port } = server.address()
      server.close(() => resolve(port))
    })
  })

function library() {
  step('the database')
  const hub = openHub()
  same('is intact', [hub.prepare('PRAGMA integrity_check').get().integrity_check, hub.prepare('PRAGMA foreign_key_check').all().length], ['ok', 0])
  same('has the note', hub.prepare('SELECT COUNT(*) AS n FROM note WHERE CAST(body AS TEXT) = ?').get(NOTE).n, 1)
  same('has everything from 0.3', OLD_TABLES.map((table) => hub.prepare(`SELECT COUNT(*) AS n FROM ${table}`).get().n >= old[table]), OLD_TABLES.map(() => true))
  hub.close()
}

// MARK: 准备

const PANEL = [500, 640]
const PREFERENCES = [
  // 先写下暂停：没有选择过时，Swift 版也不会自己开始，这里再保险一次。
  ['amai.captureIntent', '-string', 'paused'],
  ['amai.onboardingCompleted', '-bool', 'true'],
  ['AppleLanguages', '-array', 'ja'],
  ['Amai.ChatWindow.AttachScreen', '-bool', 'true'],
  ['Amai.ChatWindow.Pinned', '-bool', 'true'],
  ['Amai.ChatWindow.Frame', '-string', `{{120, 120}, {${PANEL.join(', ')}}}`],
  ['verifyControl', '-string', control],
]
/** Swift 版写的格式。快捷键是 Carbon 的键值与修饰键：T 与 ⌃⌥。 */
const CONFIGURATION = {
  screen: { interval: 20 },
  exclusions: {
    bundleIds: ['com.example.takeover'], appNames: [], defaultsRevision: 2, excludePrivateBrowsing: false,
    windowRules: [{ bundleId: 'com.example.other', titleContains: 'Synthetic secret' }],
  },
  spool: { maxBytes: 1 << 30, maxAge: 86_400 },
  memory: { language: 'en' },
  memoryGeneration: { enabled: false },
  assistant: { chatHotKey: { keyCode: 17, modifiers: 4096 + 2048 } },
}

/** 0.3 的那个条目在不在（`find-…`），或者删掉它（`delete-…`）。只看属性，系统不会弹出授权框。 */
const keychain = (what) => spawnSync('security', [what, '-s', CREDENTIAL], { stdio: 'ignore' }).status === 0
const preference = (key) => execFileSync('defaults', ['read', IDENTIFIER, key], { encoding: 'utf8' }).trim()
const settingsOf = ({ settings }) => [settings.hot_key, settings.interface_language, settings.interval, settings.excluded_windows, settings.private_windows]

const OLD_TABLES = ['capture', 'observation', 'activity', 'memory', 'note', 'person', 'link']
const old = {}

/** 换上另一份应用，像升级那样：原来的先不在了，再放上新的。 */
function install(app) {
  rmSync(place, { recursive: true, force: true })
  execFileSync('ditto', [app.path, place])
  installed = new Installation(place)
}

// MARK: 核对

const openHub = () => new DatabaseSync(join(data, 'store/amai.sqlite'), { readOnly: true })

/** 发件箱里还有多少没有送出。 */
function waiting() {
  const outbox = new DatabaseSync(join(data, 'outbox/outbox.sqlite'), { readOnly: true })
  const count = (sql) => outbox.prepare(sql).get().n
  const found = {
    batches: count("SELECT COUNT(*) AS n FROM record WHERE kind = 'batch'"), images: count('SELECT COUNT(*) AS n FROM blob WHERE uploaded = 0'),
    lost: count('SELECT COUNT(*) AS n FROM dead_letter') + count("SELECT COUNT(*) AS n FROM record WHERE kind = 'gap'"),
    refused: count("SELECT COUNT(*) AS n FROM record WHERE last_reason = 'host_upgrade_required'"),
    stream: outbox.prepare("SELECT value FROM meta WHERE key = 'stream_id'").get().value,
    written: Number(outbox.prepare("SELECT value FROM meta WHERE key = 'next_seq'").get().value) - 1,
  }
  outbox.close()
  return found
}

/** 等发件箱送完，再逐条核对 Hub 收到的：不缺、不重、同一台设备的同一个流，文字、图像都在，凭据涂掉了。 */
async function delivered(device, sent) {
  await until(() => waiting().batches === 0, 60_000)
  const { batches, lost, stream } = waiting()
  const hub = openHub()
  const problems = []
  let surfaces = 0
  const captures = hub.prepare('SELECT upper(id) AS id, device_id, stream_id, stream_seq, wall_time FROM capture WHERE stream_id IS NOT NULL AND skip_reason IS NULL').all()
  const known = new Map(captures.map((row) => [row.id, row]))
  const observation = hub.prepare(`SELECT upper(o.capture_id) AS capture, c.window_title AS title, o.text_content_id AS content, o.image_blob_id AS image, o.image_state
    FROM observation o JOIN context c ON c.id = o.context_id WHERE upper(o.id) = ?`)
  const text = hub.prepare('SELECT b.text FROM content_block cb JOIN block b ON b.id = cb.block_id WHERE cb.content_id = ? ORDER BY cb.ordinal')
  const expected = sent.flatMap(([records, count]) => expectedRecords(probe, records, count))
  for (const batch of expected) {
    const capture = known.get(batch.batch)
    if (!capture || capture.device_id !== device || capture.stream_id !== stream || capture.wall_time !== batch.wall_time) problems.push(`batch ${batch.wall_time}`)
    for (const surface of batch.surfaces) {
      surfaces += 1
      const row = observation.get(surface.id)
      const lines = row ? text.all(row.content).map(({ text }) => text) : []
      const isSame = lines.length === surface.lines.length && lines.every((line, n) => surface.lines[n].includes('sk-ant-') ? !line.includes('ProbeProbe') : line === surface.lines[n])
      if (!row || row.capture !== batch.batch || row.title !== surface.title || !isSame) problems.push(`window ${surface.title}`)
      else if (surface.image && row.image === null) problems.push(`image of ${surface.title} (${row.image_state})`)
    }
  }
  const total = `${expected.length} batches with ${surfaces} windows`
  check(problems.length === 0 && batches === 0, `the Hub has all ${total}`, `${batches} not sent; ${problems.slice(0, 3).join(', ')}`)
  const sequences = new Set(captures.map((row) => row.stream_seq))
  const [streams, gaps, loose] = ['ingest_stream', 'gap', 'ingest_stream_arrival'].map((table) => hub.prepare(`SELECT COUNT(*) AS n FROM ${table}`).get().n)
  same('each once, without a gap', [captures.length, sequences.size, lost, streams, gaps, loose], [expected.length, expected.length, 0, 1, 0, 0])
  hub.close()
}

/** 手动导出到那个文件夹。 */
async function exportAll(app) {
  const exports = app.client(ExportService)
  const { folder } = await exports.chooseFolder({})
  return exports.exportMarkdown({ folderId: folder.id })
}

async function gone() {
  check(await until(() => installed.running().length === 0, 40_000), 'it quit, and its Hub', installed.running().join(', '))
}

async function first(stream) {
  for await (const message of stream) return message
}

// MARK: Swift 版

/** 从外面使用打成测试身份的 Swift 版（takeover/swift.patch 里的 VerifyControl）：写 command.json，等 reply.json。 */
class SwiftApp {
  #next = 1

  /** 启动，等它的 Hub 起来、设备列表取到。 */
  async launch() {
    for (const name of ['command.json', 'reply.json', 'status.json']) rmSync(join(control, name), { force: true })
    installed.launch()
    let status
    const isReady = async () => {
      status = this.#read('status.json')
      return status?.hub === 'running' && status.devices.some(({ caller }) => caller)
    }
    if (!(await until(isReady, 120_000))) throw new Error(`the Swift app did not start (${JSON.stringify(status)})`)
    return status
  }

  /** 等它的状态满足 `holds`，返回那时的状态。 */
  async until(what, holds) {
    let status
    const isThere = () => (status = this.#read('status.json')) !== undefined && holds(status)
    if (!(await until(isThere, 60_000))) throw new Error(`the Swift app: no sign of ${what} (${JSON.stringify([status?.agent, status?.access, status?.device_control])})`)
    return status
  }

  /** 收下合成的批次。它至多攒八张还没有处理的画面，多出来的不保存：几批几批地给，等写进发件箱。 */
  async capture(source, from, to) {
    for (let next = from; next <= to; next += 10) {
      const last = Math.min(next + 9, to)
      await this.ask('sample', { ...source, from: next, to: last })
      if (!(await until(() => waiting().written === last))) throw new Error(`the Swift app did not take batch ${last}`)
    }
  }

  /** 送一个命令，不等回答。 */
  async tell(what, parameters = {}) {
    const id = `${this.#next++}`
    const command = join(control, 'command.json')
    writeFileSync(`${command}.new`, JSON.stringify({ id, do: what, ...parameters }))
    renameSync(`${command}.new`, command)
    return id
  }

  async ask(what, parameters) {
    rmSync(join(control, 'reply.json'), { force: true })
    const id = await this.tell(what, parameters)
    let reply
    await until(() => (reply = this.#read('reply.json'))?.id === id, 60_000)
    if (reply?.id !== id) throw new Error(`the Swift app did not answer to ${what}`)
    if (reply.error) throw new Error(`the Swift app could not ${what}: ${reply.error}`)
    return reply.result
  }

  #read(name) {
    try {
      return JSON.parse(readFileSync(join(control, name), 'utf8'))
    } catch {
      return undefined
    }
  }
}

/** 给还在运行的发信号；它们可能刚好自己走了。 */
function signal(what, name) {
  for (const pid of installed?.running(name) ?? []) {
    try {
      process.kill(pid, what)
    } catch (error) {
      if (error.code !== 'ESRCH') throw error
    }
  }
}

try {
  requirements()
  if (hasAgent) await elsewhere.start()
  else step('one of them does not carry Amai Agent: the assistant is not checked')
  const device = await prepare()
  await takeOver(device)
  await goBack(device)
  await takeOverAgain(device)
  library()
} catch (error) {
  fail(error.message)
} finally {
  signal('SIGCONT')
  // 新的应用收到信号会收尾，也请它的 Hub 退出；Swift 版不会，它的 Hub 要另外结束。
  for (const name of ['Amai', 'amai-hub']) {
    signal('SIGTERM', name)
    await until(() => (installed?.running(name) ?? []).length === 0, 40_000)
  }
  await elsewhere.stop()
  if (options.keep) console.log(`  the data was kept: ${data}, ${work}`)
  else {
    rust.erase()
    keychain('delete-generic-password')
    rmSync(work, { recursive: true, force: true })
  }
}
finish('the new app takes over from the Swift app, and the Swift app from it')
