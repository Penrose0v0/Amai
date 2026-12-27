#!/usr/bin/env node
//
// 助手与设备操控，用一份打好的应用从头走一遍：安装 Amai Agent、对话、批准、两套记忆、操作这台设备、Agent 崩溃与应用重新启动、停用与
// 移除；再与「另一台机器」上的一个配对（这台上的另一个，经 TLS），它离线、回来、不再接受这台设备。应用、它的 Hub、Agent 与后台服务都是
// 真的，只有 Agent 的执行层是模拟的（amai-agent 的 cmd/mock-acp：真的 ACP 与 MCP 调用，确定的回答），不调用任何模型。只在 macOS 上。
//
// 只用测试实例，全程暂停。它自己的 Agent 有自己的数据目录、端口与 launchd 服务。面板会出现在屏幕上，锁着屏幕时运行。
// 读屏幕与随问题带上什么不在这里：那要屏幕录制的授权，由 src/node/ui 的 e2e:node 用合成的桌面检查。
//
//   (cd <amai-agent 的检出> && make e2e)                        # 一次就够：装好 ACPX
//   (cd src/node && cargo build -p amai-node-probe)
//   scripts/node/verify-agent.mjs <应用> --agent-source <amai-agent 的检出> --probe <amai-node-probe> [--runtime <装好的 ACPX>]
//
import { execFileSync } from 'node:child_process'
import { existsSync, mkdtempSync, rmSync } from 'node:fs'
import { join, resolve } from 'node:path'
import { parseArgs } from 'node:util'

import { Agent } from './agent.mjs'
import { Installation } from './installation.mjs'
import { InstanceClient, contract } from './instance-client.mjs'
import { check, fail, finish, same, sleep, step, until } from './report.mjs'
import { addRecords } from './synthetic.mjs'

const { positionals, values: options } = parseArgs({
  allowPositionals: true,
  options: { 'agent-source': { type: 'string' }, runtime: { type: 'string' }, probe: { type: 'string' } },
})
if (positionals.length !== 1 || !options['agent-source'] || !options.probe) {
  console.error('usage: verify-agent.mjs <app> --agent-source <amai-agent checkout> --probe <amai-node-probe> [--runtime <directory>]')
  process.exit(2)
}

const { AgentPairingStep, AgentProblemKind, AgentService, AgentStatus, MemoryLinkStatus } = await contract('amai/node/v1/agent_pb')
const { ApprovalChoice, AskOutcome, AssistantService, ExchangeStatus } = await contract('amai/node/v1/assistant_pb')
const { DeviceService } = await contract('amai/node/v1/devices_pb')
const { DeviceControlState, NodeService } = await contract('amai/node/v1/node_pb')
const { DeviceCapability, DeviceControlService, DeviceGrantMode } = await contract('amai/v1/device_control_pb')
const { ObservationService } = await contract('amai/v1/observation_pb')
const { PairingService } = await contract('amai/v1/pairing_pb')
const { PrivacyLevel } = await contract('amai/v1/common_pb')

const installed = new Installation(resolve(positionals[0]))
const { data, isTest } = installed
if (!isTest || existsSync(data) || existsSync(installed.agentHome)) {
  console.error(isTest ? `✗ ${data} or ${installed.agentHome} already exists; remove what an earlier check left behind first` : `✗ ${installed.name} is not a test instance`)
  process.exit(2)
}

const source = resolve(options['agent-source'])
const PRINCIPAL = 'external:mcp:amai-agent'
const SCOPES = ['memory:general', 'memory:work', 'memory:goals', 'memory:social', 'memory:health', 'memory:finance', 'activity', 'observation']
const RECORDS = { tag: 'E', base: Math.floor(Date.now() / 1000) - 3600, images: 0 }

// 服务的名称由数据目录决定，路径要短。
const work = mkdtempSync('/tmp/amai-agent-check-')
const mock = join(work, 'mock-acp')
const runtime = resolve(options.runtime ?? join(source, '.amai-agent/e2e/runtime'))
const program = join(installed.programs, 'amai-agent')

let app
let assistant
let agents
let node
let device

// MARK: 使用应用

async function first(stream) {
  for await (const message of stream) return message
}

function connect() {
  app = new InstanceClient(data)
  assistant = app.client(AssistantService)
  agents = app.client(AgentService)
  node = app.client(NodeService)
}

/** Agent 的状态：等到它满足 `holds`，或者等得太久。 */
async function agentWhen(holds, limit = 40_000) {
  let state
  await until(async () => holds((state = (await first(agents.watchAgent({}))).state)), limit)
  return state
}
const isConnected = ({ status, working }) => status === AgentStatus.CONNECTED && !working

const conversation = async () => (await first(assistant.watchConversation({}))).update.value
const pending = async () => (await first(assistant.watchApprovals({}))).approvals
const isPanelShown = async () => (await app.look()).windows.some(({ page, visible }) => page === 'assistant' && visible)

/** 问一个问题，等它开始执行。 */
async function ask(question) {
  const { outcome, problem } = await assistant.ask({ question })
  if (outcome !== AskOutcome.STARTED) throw new Error(`"${question}" was not asked: ${AskOutcome[outcome]} ${problem ? AgentProblemKind[problem.kind] : ''}`)
}

/** 最后的一问一答，等它结束。 */
async function answered() {
  let state
  const isOver = async () => !(state = await conversation()).busy && state.exchanges.length > 0
  if (!(await until(isOver, 40_000))) throw new Error(`"${state.exchanges.at(-1)?.question}" was not answered`)
  return state.exchanges.at(-1)
}

async function answer(question) {
  await ask(question)
  return (await answered()).answer
}

/** 下一个等用户决定的操作。 */
async function card() {
  let approvals
  if (!(await until(async () => (approvals = await pending()).length > 0))) throw new Error('nothing asks for approval')
  return approvals[0]
}

/** 问一个会引出一次批准的问题，照 `choice` 回答，返回那一项与最后的回答。 */
async function decided(question, choice) {
  await ask(question)
  const asked = await card()
  await assistant.decideApproval({ id: asked.id, choice })
  return [asked, (await answered()).answer]
}

const grant = (capability, mode) =>
  app.client(DeviceControlService).setDeviceGrant({ grant: { principal: PRINCIPAL, deviceId: device.id, capability, mode } })

/** 它读得到哪些记忆：全部范围到同一级。 */
async function allow(level) {
  const ceilings = level === undefined ? [] : SCOPES.map((scope) => ({ scope, level }))
  const { problem } = await agents.applyMemoryAccess({ ceilings })
  if (problem) throw new Error(`the access was not saved: ${AgentProblemKind[problem.kind]} ${problem.message}`)
}

// MARK: 装在这台设备上

const here = new Agent(program, installed.agentHome, { mock, runtime })

async function install() {
  step('an app without an agent')
  addRecords(installed, resolve(options.probe), RECORDS, 8)
  connect()
  installed.launch('--background')
  await app.look()
  await app.setUpPaused()
  const none = await agentWhen(() => true)
  same('it says that no agent is set up, and that one can be installed', [AgentStatus[none.status], none.canInstall], ['NOT_SET_UP', true])
  const { outcome, problem } = await assistant.ask({ question: 'hello' })
  check(outcome === AskOutcome.FAILED && problem, 'a question is not lost: it says why it was not asked', AskOutcome[outcome])
  const observations = app.client(ObservationService)
  let found
  await until(async () => (found = (await observations.searchObservations({ keywords: 'walrus', pageSize: 50 })).hits).length >= 8)
  check(found.length >= 8, 'recordings arrive and can be searched without one', `${found.length}`)
  for (const { id } of found) await observations.setObservationPrivacy({ observationId: id, level: PrivacyLevel.L1 })
  device = (await app.client(PairingService).listDevices({})).devices.find(({ isCaller }) => isCaller)

  step('installing it on this device')
  await here.prepare()
  await agents.installAgent({})
  const state = await agentWhen(isConnected)
  same('it is connected', [AgentStatus[state.status], state.local, state.problem?.message], ['CONNECTED', true, undefined])
  here.program = join(installed.agentHome, 'bin/amai-agent')
  check(here.service, 'launchd runs it, not the app')
}

async function talk() {
  step('conversations')
  same('a question is answered', await answer('hello'), 'echo: hello')
  same('the next one belongs to the same conversation', await answer('SEEN hello'), 'yes')
  same('it is told which device this is', await answer(`SEEN Device: ${device.name}`), 'yes')
  await assistant.startConversation({})
  same('a new one starts empty', (await conversation()).exchanges.length, 0)
  await answer('the second one')
  const { conversations } = await assistant.listConversations({})
  same('both are in the history, the latest first', conversations.slice(0, 2).map(({ title }) => title), ['the second one', 'hello'])
  await assistant.openConversation({ id: conversations[1].id, archived: false })
  await until(async () => (await conversation()).exchanges.length === 3)
  same('the first one opens again', (await conversation()).exchanges.map(({ question }) => question)[0], 'hello')
  same('and goes on', await answer('SEEN hello'), 'yes')

  same('a password is not sent', AskOutcome[(await assistant.ask({ question: 'my password is hunter2' })).outcome], 'WITHHELD')
  await answer('first line\npassword: hunter2\nthird line')
  const { exchanges } = await conversation()
  check(!JSON.stringify(exchanges).includes('hunter2') && exchanges.at(-1).answer.includes('third line'), 'only the line with a password is withheld', exchanges.at(-1).answer)

  await ask('SLEEP')
  check((await conversation()).busy, 'a long turn runs')
  await assistant.stop({})
  same('and can be stopped', ExchangeStatus[(await answered()).status], 'INTERRUPTED')
}

async function approve() {
  step('approvals')
  check(!(await isPanelShown()), 'the panel is not open')
  await ask('RUN touch report.txt')
  const asked = await card()
  // 标题就是整条命令时，Agent 不再给一遍详情。
  const { title, detail, grant, machine } = asked.source.value
  check(asked.source.case === 'agent' && `${title}\n${detail}`.includes('touch report.txt') && grant !== '' && machine !== '',
    'the whole command and the machine are shown', JSON.stringify(asked.source))
  check(await until(isPanelShown), 'the panel appears by itself')
  await assistant.decideApproval({ id: asked.id, choice: ApprovalChoice.DENY })
  same('denied: it does not run', (await answered()).answer, 'run refused')
  check(await until(async () => !(await isPanelShown())), 'and the panel goes away again')
  same('allowed once: it runs', (await decided('RUN touch report.txt', ApprovalChoice.ONCE))[1], 'run allowed')
  same('it asks again, and is allowed in this conversation', (await decided('RUN touch report.txt', ApprovalChoice.LONGER))[1], 'run allowed')
  same('the same command no longer asks', await answer('RUN touch report.txt'), 'run allowed')
  same('another one does', (await decided('RUN touch other.txt', ApprovalChoice.DENY))[1], 'run refused')
}

async function remember() {
  step('the two memories')
  await allow(PrivacyLevel.L1)
  const { memory } = await agentWhen(({ memory }) => memory.status === MemoryLinkStatus.CONNECTED)
  same('the agent reaches the Hub', [MemoryLinkStatus[memory.status], memory.tools > 0], ['CONNECTED', true])
  same('with the levels that were chosen', (await agents.getMemoryAccess({})).ceilings.map(({ scope }) => scope).sort(), [...SCOPES].sort())
  const search = 'CALL amai/search_observations {"query": "walrus"}'
  check((await answer(search)).includes('Probe E'), 'it finds what was recorded')
  check((await answer('CALL memory_write {"text": "The launch is on Friday", "kind": "fact"}')).includes('Remembered'), 'it writes its own memory')
  await assistant.startConversation({})
  check((await answer('CALL memory_search {"query": "launch"}')).includes('Friday'), 'and finds it in another conversation')
  await allow()
  check(!(await answer(search)).includes('Probe E'), 'without the access it finds nothing, at once')
}

async function operate() {
  step('operating this device')
  await allow(PrivacyLevel.L1)
  await agentWhen(({ memory }) => memory.status === MemoryLinkStatus.CONNECTED)
  const command = `CALL amai/run_command ${JSON.stringify({ device: device.name, command: 'echo from-$(uname)' })}`
  check(!(await answer(command)).includes('from-Darwin'), 'it is off until the user allows it')
  await node.setDeviceControl({ allowed: true })
  const isReady = async () => (await node.getStatus({})).status.deviceControl.state === DeviceControlState.READY
  check(await until(isReady), 'the device waits for operations once it is allowed')
  check(!(await answer(command)).includes('from-Darwin'), 'an agent without the permission is refused without asking')
  await grant(DeviceCapability.COMMAND, DeviceGrantMode.ASK)
  const [asked, refused] = await decided(command, ApprovalChoice.DENY)
  const { value } = asked.source
  same('it asks: which device, the whole command, only once', [asked.source.case, value.deviceName, value.operation?.action.value.command, value.leaseSeconds],
    ['device', device.name, 'echo from-$(uname)', 0])
  check(!refused.includes('from-Darwin'), 'denied: it does not run')
  const [, result] = await decided(command, ApprovalChoice.ONCE)
  check(result.includes('from-Darwin'), 'allowed: it runs here, and the agent gets the result', result)
  await node.setDeviceControl({ allowed: false })
  await until(async () => (await node.getStatus({})).status.deviceControl.state === DeviceControlState.UNSPECIFIED)
  check(!(await answer(command)).includes('from-Darwin'), 'switched off: the permission stays, but nothing runs')
}

async function restart() {
  step('restarts')
  await ask('SLEEP')
  process.kill(here.service, 'SIGKILL')
  const began = Date.now()
  await until(async () => !isConnected(await agentWhen(() => true)))
  await agentWhen(isConnected, 60_000)
  const cut = await answered()
  check(cut.status !== ExchangeStatus.COMPLETE, `the agent crashed and is back after ${((Date.now() - began) / 1000).toFixed(1)} s; the turn says that it was cut short`, ExchangeStatus[cut.status])
  same('and it answers again', await answer('still there'), 'echo: still there')
  const running = here.service
  await app.quit()
  await until(() => installed.running().length === 0, 40_000)
  same('the agent keeps running without the app', here.service, running)
  connect()
  installed.launch('--background')
  await app.connected()
  await agentWhen(isConnected)
  const { conversations } = await assistant.listConversations({})
  check(conversations.some(({ title }) => title === 'hello'), 'the app finds it again, with the conversations')
}

async function leave() {
  step('switching it off, and removing it')
  await agents.setAgentEnabled({ enabled: false })
  const off = await agentWhen(({ status, working }) => status === AgentStatus.DISABLED && !working)
  same('it is off, and its service has stopped', [AgentStatus[off.status], here.service], ['DISABLED', undefined])
  await agents.setAgentEnabled({ enabled: true })
  same('it is on again', AgentStatus[(await agentWhen(isConnected)).status], 'CONNECTED')
  same('and answers', await answer('back again'), 'echo: back again')
  await agents.forgetAgent({})
  const gone = await agentWhen(({ status, working }) => status === AgentStatus.NOT_SET_UP && !working)
  same('removed: the service has stopped', [AgentStatus[gone.status], here.service], ['NOT_SET_UP', undefined])
  const { grants } = await app.client(DeviceControlService).getDeviceControl({})
  same('it may do nothing any more', [(await agents.getMemoryAccess({})).ceilings.length, grants.filter(({ principal }) => principal === PRINCIPAL).length], [0, 0])
  check(existsSync(join(installed.agentHome, 'state')), 'its data stays where it was')
}

// MARK: 在另一台机器上

const there = new Agent(program, join(work, 'elsewhere'), { remote: true, mock, runtime })

async function pair() {
  step('an agent on another machine')
  await there.prepare()
  const isAt = (wanted) => ({ pairing }) => pairing?.step === wanted
  await agents.beginAgentPairing({})
  await agents.requestAgentPairing({ address: there.address })
  const failed = await agentWhen(({ pairing }) => pairing?.problem)
  same('it does not run: it says that it cannot be reached', AgentProblemKind[failed.pairing?.problem?.kind], 'UNREACHABLE')
  await there.start()
  await agents.requestAgentPairing({ address: there.address })
  check((await agentWhen(isAt(AgentPairingStep.CODE))).pairing, 'it runs, and shows a code')
  await agents.submitAgentPairingCode({ code: '0000-0000' })
  const { pairing } = await agentWhen(({ pairing }) => pairing?.problem)
  same('a wrong code may be tried again', [AgentProblemKind[pairing?.problem?.kind], pairing?.problem?.attemptsLeft], ['WRONG_CODE', 2])
  await agents.submitAgentPairingCode({ code: (await there.code()).toLowerCase() })
  const state = await agentWhen(isConnected)
  same('the code connects to it', [AgentStatus[state.status], state.local, state.place !== ''], ['CONNECTED', false, true])
  same('it answers over TLS', await answer('hello from afar'), 'echo: hello from afar')

  // 给它个人记忆时 Hub 要接受别的机器的连接。「另一台机器」就在这台上，只开在回环地址上。
  await app.client(DeviceService).setNetworkAccess({ enabled: true, host: '127.0.0.1' })
  await allow(PrivacyLevel.L1)
  const { memory } = await agentWhen(({ memory }) => memory.status === MemoryLinkStatus.CONNECTED)
  same('it reaches the Hub over the network', MemoryLinkStatus[memory.status], 'CONNECTED')
  check((await answer('CALL amai/search_observations {"query": "walrus"}')).includes('Probe E'), 'and finds what was recorded')

  await there.stop()
  same('it stops: the app says so', AgentStatus[(await agentWhen(({ status }) => status === AgentStatus.OFFLINE)).status], 'OFFLINE')
  await there.start()
  same('it is back: so is the connection', AgentStatus[(await agentWhen(isConnected, 60_000)).status], 'CONNECTED')
  same('and it answers', await answer('welcome back'), 'echo: welcome back')

  there.run('clients', 'rm', (await there.get('/v1/clients'))[0].id)
  const refused = await agentWhen(({ status }) => status === AgentStatus.NEEDS_PAIRING, 60_000)
  same('removed over there: it asks to pair again', AgentStatus[refused.status], 'NEEDS_PAIRING')
  await agents.forgetAgent({})
  await there.stop()
}

try {
  execFileSync('go', ['build', '-o', mock, './cmd/mock-acp'], { cwd: source, stdio: 'inherit' })
  installed.forgetPreferences()
  await install()
  await talk()
  await approve()
  await remember()
  await operate()
  await restart()
  await leave()
  await pair()
  step('quitting')
  await app.quit()
  check(await until(() => installed.running().length === 0, 40_000), 'nothing is left')
} catch (error) {
  fail(error.message)
} finally {
  if (installed.running('Amai').length > 0) await app?.quit().catch(() => {})
  await until(() => installed.running().length === 0, 40_000)
  await there.stop()
  await sleep(500)
  installed.erase()
  rmSync(work, { recursive: true, force: true })
}
finish('the assistant works with Amai Agent, here and on another machine')
