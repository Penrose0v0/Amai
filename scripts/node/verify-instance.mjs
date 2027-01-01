#!/usr/bin/env node
//
// 从外面检查一份打好的应用真的能用：第一次打开、走完引导、打开每个窗口、换界面语言、经它使用 Hub、退出、再次启动，
// 看数据与选择有没有留下。macOS 与 Windows 通用。各页的样子由 tour-instance.mjs 拍下来给人看。
//
// 只检查测试实例（AMAI_VARIANT=test-<名字> 打出来的包）：程序与要发布的相同，标识、数据与凭据是自己的，不碰正式与开发的安装。
// 全程不记录屏幕：先暂停再完成引导，而且被检查的实例什么也看不见（src/node/app/src/verify.rs）。会打开几个窗口，内容都是空的
// 或合成的。Windows 上从 SSH 里运行时，应用经计划任务在已登录的桌面上启动。
//
// 用法（先在 src/node/ui 里 npm ci）：
//   AMAI_VARIANT=test-release scripts/node/bundle-macos.sh release
//   scripts/node/verify-instance.mjs ".build/node-test/Amai Test release.app" [选项]
//   node scripts\node\verify-instance.mjs "%LOCALAPPDATA%\Programs\Amai Test release" [选项]
//
//   --data <目录>          先放进一份已有的数据（数据目录的副本，只用合成的），检查它被原地接手
//   --preferences <plist>  只在 macOS 上：同一份数据的偏好（`defaults export` 的结果）。"正在记录"会改成暂停
//   --beside <应用>        另一个测试实例从头到尾都在旁边运行，检查两个互不影响
//   --keep                 结束后留下实例的数据
//
import { execFileSync } from 'node:child_process'
import { appendFileSync, cpSync, existsSync, mkdirSync, readFileSync, readdirSync } from 'node:fs'
import { homedir } from 'node:os'
import { join, resolve } from 'node:path'
import { parseArgs } from 'node:util'

import { Installation } from './installation.mjs'
import { InstanceClient, contract } from './instance-client.mjs'
import { check, fail, finish, ok, same, sleep, step, until } from './report.mjs'

const { positionals, values: options } = parseArgs({
  allowPositionals: true,
  options: { data: { type: 'string' }, preferences: { type: 'string' }, beside: { type: 'string' }, keep: { type: 'boolean' } },
})
if (positionals.length !== 1) {
  console.error('usage: verify-instance.mjs <app> [--data <directory>] [--preferences <plist>] [--beside <app>] [--keep]')
  process.exit(2)
}

const { InterfaceLanguage, IssueKind, NodeService, PermissionKind, PermissionState, RecordingState } = await contract('amai/node/v1/node_pb')
const { AssistantService } = await contract('amai/node/v1/assistant_pb')
const { ExportService } = await contract('amai/node/v1/export_pb')
const { NoteService } = await contract('amai/v1/note_pb')
const { PrivacyService } = await contract('amai/v1/privacy_pb')
const { PrivacyLevel } = await contract('amai/v1/common_pb')

const installed = testInstance(positionals[0])
const other = options.beside && testInstance(options.beside)
const general = { scope: { case: 'category', value: 'general' } }

let app
let beside
try {
  const running = other && await startBeside()
  await verify()
  if (other) await isUntouched(running)
} catch (error) {
  fail(error.message)
  await app?.quit().catch(() => {})
} finally {
  await beside?.quit().catch(() => {})
  await until(() => installed.running().length === 0 && !other?.running().length)
  if (options.keep) console.log(`  the data was kept: ${installed.data}`)
  else installed.erase()
  other?.erase()
}
finish(`${installed.name} ${installed.version} works`)

function testInstance(path) {
  const found = new Installation(resolve(path))
  if (!found.isTest) {
    console.error(`✗ ${path} is not a test instance; package one with AMAI_VARIANT=test-<name>`)
    process.exit(2)
  }
  if (existsSync(found.data)) {
    console.error(`✗ ${found.data} already exists; remove what an earlier check left behind first`)
    process.exit(2)
  }
  return found
}

async function startBeside() {
  step(`starting ${other.name}, which stays open all the time`)
  other.forgetPreferences()
  beside = new InstanceClient(other.data)
  other.launch('--background')
  await beside.setUpPaused()
  ok('it runs with a Hub of its own')
  return other.running()
}

async function isUntouched(running) {
  step(other.name)
  same('it runs on as before', other.running(), running)
  await beside.connected()
  same('nothing written in the first instance is in this one', (await beside.client(NoteService).listNotes({ scope: general })).notes, [])
}

async function verify() {
  step(`first start of ${installed.name} ${installed.version}`)
  installed.forgetPreferences()
  if (options.data) cpSync(resolve(options.data), installed.data, { recursive: true })
  if (options.preferences) {
    execFileSync('defaults', ['import', installed.identifier, resolve(options.preferences)])
    execFileSync('defaults', ['write', installed.identifier, 'amai.captureIntent', 'paused'])
  }
  app = new InstanceClient(installed.data)
  let node = app.client(NodeService)
  const { pid } = await start()
  let status = await connected()
  const versions = [status.appVersion, status.hub.hubVersion]
  check(versions.every((version) => version === installed.version), `the app and the Hub are version ${installed.version}`, versions.join(', '))
  const issues = status.issues.map(({ kind }) => IssueKind[kind]).join(', ')
  if (options.data) console.log(`    issues: ${issues || 'none'}`)
  else check(status.onboardingRequired && issues === '', 'it asks to be set up and reports no issues', issues)
  for (const { kind, state } of status.permissions) console.log(`    ${PermissionKind[kind]}: ${PermissionState[state]}`)
  const before = await statistics()
  if (options.data) {
    console.log(`    ${before.captures} captures, ${before.activities} activities, ${before.memories} memories, ${before.notes} notes, ${before.people} people`)
    check(before.activities + before.memories + before.notes > 0, 'the existing data was taken over')
  }

  await node.setRecording({ recording: false })
  if (status.onboardingRequired) {
    step('onboarding')
    const seen = await shown('onboarding')
    check(seen.windows.length === 1, 'nothing else is open', pages(seen))
    await node.finishOnboarding({})
  }
  status = (await node.getStatus({})).status
  check(!status.onboardingRequired && status.recording.state === RecordingState.PAUSED, 'the app is set up and paused', RecordingState[status.recording.state])

  step('windows, in each language')
  const { preferences } = await node.getPreferences({})
  for (const [name, locale] of [['EN', 'en'], ['JA', 'ja'], ['ZH_HANS', 'zh-Hans']]) {
    await node.updatePreferences({ interfaceLanguage: InterfaceLanguage[name] })
    for (const page of ['main', 'settings']) {
      await app.open(page)
      await shown(page, locale)
    }
    // 从外面改的语言，打开着的页面不知道。
    for (const page of ['main', 'settings']) await closed(page)
  }
  // 助手的页面收起之后还留几分钟，只在最后的语言里看。没有固定的面板一失去焦点就收起。
  await app.client(AssistantService).setPanelOptions({ pinned: true })
  await app.open('assistant')
  await shown('assistant', 'zh-Hans')
  for (const page of ['main', 'settings']) {
    await app.open(page)
    await shown(page)
  }
  const { own } = await app.look()
  check(own?.listed >= 3 && own.excluded === own.listed, `all its windows on the screen (${own?.listed}) are left out of what is recorded`, JSON.stringify(own))
  for (const page of ['main', 'settings']) await closed(page)
  await node.updatePreferences({ interfaceLanguage: preferences.interfaceLanguage })

  step('its Hub, through the app')
  const notes = () => app.client(NoteService)
  const body = 'A note written by verify-instance.mjs.'
  await notes().createNote({ scope: general, body, privacyLevel: PrivacyLevel.L0 })
  const isKept = async () => (await notes().listNotes({ scope: general })).notes.some((note) => note.body === body)
  check(await isKept(), 'a note was written and read back')

  step('exporting to a folder')
  mkdirSync(app.folder)
  const exports = () => app.client(ExportService)
  const { folder } = await exports().chooseFolder({})
  const exported = await exports().exportMarkdown({ folderId: folder.id })
  const file = join(app.folder, 'general.md')
  check(exported.written > 0 && readFileSync(file, 'utf8').includes(body), `${exported.written} files were written, with the note`, JSON.stringify(exported))
  appendFileSync(file, 'Changed by hand.\n')
  const again = await exports().exportMarkdown({ folderId: folder.id })
  same('exporting again leaves alone what was changed by hand', [again.written, again.conflicts.map(({ path }) => path)], [0, ['general.md']])

  step('opening it again while it runs')
  for (const again of ['reopen', 'launch']) {
    installed[again]()
    const seen = await shown('main')
    await settles(() => installed.running('Amai').length === 1, 'only one copy is running')
    check(seen.pid === pid, 'it is the first one')
    await closed('main')
  }

  step('restarting itself')
  const replaced = installed.running()
  await app.open('settings')
  await shown('settings')
  // 「高级」里的最后一组：第一个按钮是「重新启动」。
  await app.press('settings', '[role=tab]:last-of-type')
  // 停在哪一页由 WebKit 攒约半秒再写进文件：像用户那样隔一下再点。
  await sleep(1500)
  await settles(() => app.press('settings', '[role=tabpanel][data-state=active] section:last-of-type button').then(() => true, () => false), 'the button in the settings was pressed')
  const asked = Date.now()
  const isReplaced = () => {
    const now = installed.running()
    return now.length === replaced.length && !now.some((pid) => replaced.includes(pid))
  }
  await settles(isReplaced, 'the app and its Hub are new processes and nothing is left of the old ones', () => `${replaced} → ${installed.running()}`)
  status = await connected()
  console.log(`    after ${seconds(asked)} s`)
  check(!status.onboardingRequired && status.recording.state === RecordingState.PAUSED, 'it is set up and paused as before', RecordingState[status.recording.state])
  // 不指明哪一页，与菜单里的「设置…」相同。
  await node.openSettings({})
  await shown('settings')
  await settles(() => app.press('settings', '[role=tab]:last-of-type[aria-selected=true]').then(() => true, () => false), 'the settings are on the page used last')
  check((await panel()).pinned, 'the assistant is still pinned')

  step('quitting')
  await quit()

  step('starting at login')
  app = new InstanceClient(installed.data)
  node = app.client(NodeService)
  await start('--background')
  status = await connected()
  const visible = (await app.look()).windows.filter((window) => window.visible)
  check(visible.length === 0, 'no window opens', visible.map(({ page }) => page).join(', '))
  check(!status.onboardingRequired && status.recording.state === RecordingState.PAUSED, 'it is still set up and paused', RecordingState[status.recording.state])
  check(await isKept(), 'the note is still there')
  const after = await statistics()
  // 暂停时每隔一会儿留下一条"用户暂停"的占位，里面没有屏幕上的内容。
  const recorded = ({ captures, skippedCaptures, observations }) => captures - skippedCaptures + observations
  check(recorded(after) <= recorded(before), 'nothing on the screen was recorded', `${recorded(after) - recorded(before)} captures and windows`)
  // 不经过它自己的菜单：macOS 上注销、关机与 scripts/switch/switch-daily.sh 都这样让它退出，Windows 上是安装与卸载程序。
  await quit(() => process.platform === 'win32'
    ? installed.launch('--quit')
    : execFileSync('osascript', ['-e', `tell application "${installed.path}" to quit`], { stdio: 'ignore', timeout: 40_000 }))

  step('the logs')
  const logs = join(installed.data, 'logs')
  const lines = readdirSync(logs).flatMap((name) => readFileSync(join(logs, name), 'utf8').split('\n').map((text) => ({ name, text })))
  // Hub 的日志是 JSON。
  const errors = lines.filter(({ text }) => / ERROR |"level":"ERROR"/.test(text))
  check(errors.length === 0, `no errors in ${lines.length} lines`, `\n${errors.slice(0, 5).map(({ text }) => text).join('\n')}`)
  check(!lines.some(({ name, text }) => name.startsWith('node.log') && text.includes(homedir())), 'the app wrote no path inside the home directory')
  for (const { text } of lines.filter(({ text }) => / WARN |"level":"WARN"/.test(text)).slice(0, 10)) console.log(`    ${text}`)
}

/** 启动，等它能回答。 */
async function start(...args) {
  installed.launch(...args)
  try {
    return await app.look()
  } catch (error) {
    throw new Error(`the app did not start (${error.message}); see ${join(installed.data, 'logs')}`)
  }
}

async function quit(ask = () => app.quit()) {
  const asked = Date.now()
  await ask()
  await settles(() => installed.running().length === 0, 'the app and its Hub are gone')
  console.log(`    after ${seconds(asked)} s`)
}

function seconds(since) {
  return ((Date.now() - since) / 1000).toFixed(1)
}

async function closed(page) {
  await app.close(page)
  for (let waited = 0; pages(await app.look()).includes(page); waited += 1) {
    if (waited === 50) return fail(`the ${page} window does not close`)
    await sleep(100)
  }
}

async function connected() {
  const status = await app.connected()
  ok('the Hub is connected')
  return status
}

/** 等一个窗口可见、页面里有文字，语言对得上。返回这时所有的窗口。 */
async function shown(page, locale) {
  let seen
  const content = () => seen?.windows.find((window) => window.page === page)?.content
  await settles(async () => {
    seen = await app.look()
    const window = seen.windows.find((window) => window.page === page)
    return window?.visible && window.content?.text > 0 && (!locale || window.content.language === locale)
  }, `the ${page} window shows its content${locale ? ` in ${locale}` : ''}`, () => JSON.stringify(content()))
  if (content()?.alerts > 0) fail(`the ${page} window reports ${content().alerts} problem(s)`)
  return seen
}

function pages(seen) {
  return seen.windows.map(({ page }) => page).join(', ')
}

/** 助手面板现在的状态。 */
async function panel() {
  for await (const { state } of app.client(AssistantService).watchPanel({})) return state
}

function statistics() {
  return app.client(PrivacyService).getStatistics({})
}

/** 等到成立，记一项。没有等到时，`found` 说现在是什么样子。 */
async function settles(holds, what, found = () => '') {
  const isSettled = await until(holds)
  check(isSettled, what, found() ? `not in time (${found()})` : 'not in time')
}
