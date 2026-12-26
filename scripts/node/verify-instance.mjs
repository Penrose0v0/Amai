#!/usr/bin/env node
//
// 从外面检查一份打好的应用真的能用：第一次打开、走完引导、打开每个窗口、换界面语言、经它使用 Hub、退出、再次启动，
// 看数据与选择有没有留下。macOS 与 Windows 通用。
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
//   --pictures <目录>      把各窗口在三种语言下的样子存成 PNG
//   --keep                 结束后留下实例的数据
//
import { execFileSync, spawn } from 'node:child_process'
import { cpSync, existsSync, mkdirSync, readFileSync, readdirSync, rmSync } from 'node:fs'
import { homedir } from 'node:os'
import { join, resolve } from 'node:path'
import { parseArgs } from 'node:util'

import { InstanceClient, contract, sleep } from './instance-client.mjs'

const { positionals, values: options } = parseArgs({
  allowPositionals: true,
  options: {
    data: { type: 'string' }, preferences: { type: 'string' }, pictures: { type: 'string' }, keep: { type: 'boolean' },
  },
})
if (positionals.length !== 1) {
  console.error('usage: verify-instance.mjs <app> [--data <directory>] [--preferences <plist>] [--pictures <directory>] [--keep]')
  process.exit(2)
}

const { HubPhase, InterfaceLanguage, IssueKind, NodeService, PermissionKind, PermissionState, RecordingState } = await contract('amai/node/v1/node_pb')
const { AssistantService } = await contract('amai/node/v1/assistant_pb')
const { NoteService } = await contract('amai/v1/note_pb')
const { PrivacyService } = await contract('amai/v1/privacy_pb')
const { PrivacyLevel } = await contract('amai/v1/common_pb')

const windows = process.platform === 'win32'
const installed = locate(resolve(positionals[0]))
if (!/^test-[a-z0-9-]{1,24}$/.test(installed.variant)) {
  console.error(`✗ ${positionals[0]} is not a test instance; package one with AMAI_VARIANT=test-<name>`)
  process.exit(2)
}
// 与 src/node/core/src/instance.rs 相同。
const own = {
  data: join(windows ? process.env.LOCALAPPDATA : join(homedir(), 'Library/Application Support'), installed.variant.replace('test-', 'Amai-Test-')),
  memory: join(homedir(), `.amai-${installed.variant}`),
}
if (existsSync(own.data)) {
  console.error(`✗ ${own.data} already exists; remove what an earlier check left behind first`)
  process.exit(2)
}

let failures = 0
const step = (text) => console.log(`→ ${text}`)
const ok = (text) => console.log(`  ✓ ${text}`)
const fail = (text) => {
  failures += 1
  console.log(`  ✗ ${text}`)
}
const check = (holds, text, found = '') => (holds ? ok(text) : fail(`${text}${found === '' ? '' : `: ${found}`}`))

let app
try {
  await verify()
} catch (error) {
  fail(error.message)
  await app?.quit().catch(() => {})
} finally {
  for (let waited = 0; running().length > 0 && waited < 200; waited += 1) await sleep(100)
  if (options.keep) console.log(`  the data was kept: ${own.data}`)
  else erase()
}
console.log(failures === 0 ? `✓ ${installed.name} ${installed.version} works` : `✗ ${failures} check(s) failed`)
process.exit(failures > 0 ? 1 : 0)

async function verify() {
  step(`first start of ${installed.name} ${installed.version}`)
  forgetPreferences()
  if (options.data) cpSync(resolve(options.data), own.data, { recursive: true })
  if (options.preferences) {
    execFileSync('defaults', ['import', installed.identifier, resolve(options.preferences)])
    execFileSync('defaults', ['write', installed.identifier, 'amai.captureIntent', 'paused'])
  }
  app = new InstanceClient(own.data)
  let node = app.client(NodeService)
  const { pid } = await start()
  let status = await connected(node)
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
    await keep('first')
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
    await keep(locale)
    // 从外面改的语言，打开着的页面不知道。
    for (const page of ['main', 'settings']) await closed(page)
  }
  // 助手的页面收起之后还留几分钟，只在最后的语言里看。没有固定的面板一失去焦点就收起。
  await app.client(AssistantService).setPanelOptions({ pinned: true })
  await app.open('assistant')
  await shown('assistant', 'zh-Hans')
  await keep('zh-Hans')
  await node.updatePreferences({ interfaceLanguage: preferences.interfaceLanguage })

  step('its Hub, through the app')
  const notes = () => app.client(NoteService)
  const scope = { scope: { case: 'category', value: 'general' } }
  const body = 'A note written by verify-instance.mjs.'
  await notes().createNote({ scope, body, privacyLevel: PrivacyLevel.L0 })
  const isKept = async () => (await notes().listNotes({ scope })).notes.some((note) => note.body === body)
  check(await isKept(), 'a note was written and read back')

  step('opening it again while it runs')
  for (const again of windows ? [launch] : [reopen, launch]) {
    again()
    const seen = await shown('main')
    await until(() => running('Amai').length === 1, 'only one copy is running')
    check(seen.pid === pid, 'it is the first one')
    await closed('main')
  }

  step('quitting')
  await quit()

  step('starting at login')
  app = new InstanceClient(own.data)
  node = app.client(NodeService)
  await start('--background')
  status = await connected(node)
  const visible = (await app.look()).windows.filter((window) => window.visible)
  check(visible.length === 0, 'no window opens', visible.map(({ page }) => page).join(', '))
  check(!status.onboardingRequired && status.recording.state === RecordingState.PAUSED, 'it is still set up and paused', RecordingState[status.recording.state])
  check(await isKept(), 'the note is still there')
  const after = await statistics()
  check(after.captures === before.captures, 'nothing was recorded', `${after.captures - before.captures} captures`)
  await quit()

  step('the logs')
  const logs = join(own.data, 'logs')
  const lines = readdirSync(logs).flatMap((name) => readFileSync(join(logs, name), 'utf8').split('\n').map((text) => ({ name, text })))
  // Hub 的日志是 JSON。
  const errors = lines.filter(({ text }) => / ERROR |"level":"ERROR"/.test(text))
  check(errors.length === 0, `no errors in ${lines.length} lines`, `\n${errors.slice(0, 5).map(({ text }) => text).join('\n')}`)
  check(!lines.some(({ name, text }) => name.startsWith('node.log') && text.includes(homedir())), 'the app wrote no path inside the home directory')
  for (const { text } of lines.filter(({ text }) => / WARN |"level":"WARN"/.test(text)).slice(0, 10)) console.log(`    ${text}`)
}

/** 启动，等它能回答。 */
async function start(...args) {
  launch(...args)
  try {
    return await app.look()
  } catch (error) {
    throw new Error(`the app did not start (${error.message}); see ${join(own.data, 'logs')}`)
  }
}

async function quit() {
  const asked = Date.now()
  await app.quit()
  await until(() => running().length === 0, 'the app and its Hub are gone')
  console.log(`    after ${((Date.now() - asked) / 1000).toFixed(1)} s`)
}

async function closed(page) {
  await app.close(page)
  for (let waited = 0; pages(await app.look()).includes(page); waited += 1) {
    if (waited === 50) return fail(`the ${page} window does not close`)
    await sleep(100)
  }
}

async function connected(node) {
  let status
  await until(async () => {
    status = (await node.getStatus({})).status
    return status.hub?.phase === HubPhase.CONNECTED
  }, 'the Hub is connected', 120_000, () => HubPhase[status?.hub?.phase])
  return status
}

/** 等一个窗口可见、页面里有文字，语言对得上。返回这时所有的窗口。 */
async function shown(page, locale) {
  let seen
  const content = () => seen?.windows.find((window) => window.page === page)?.content
  await until(async () => {
    seen = await app.look()
    const window = seen.windows.find((window) => window.page === page)
    return window?.visible && window.content?.text > 0 && (!locale || window.content.language === locale)
  }, `the ${page} window shows its content${locale ? ` in ${locale}` : ''}`, 20_000, () => JSON.stringify(content()))
  if (content()?.alerts > 0) fail(`the ${page} window reports ${content().alerts} problem(s)`)
  return seen
}

/** 存下现在各窗口的样子。 */
async function keep(name) {
  if (!options.pictures) return
  mkdirSync(options.pictures, { recursive: true })
  for (const { page, picture } of (await app.look({ pictures: true })).windows) if (picture) cpSync(picture, join(options.pictures, `${name}-${page}.png`))
}

function pages(seen) {
  return seen.windows.map(({ page }) => page).join(', ')
}

function statistics() {
  return app.client(PrivacyService).getStatistics({})
}

async function until(holds, what, limit = 20_000, found = () => '') {
  for (const deadline = Date.now() + limit; Date.now() < deadline; await sleep(200)) if (await holds()) return ok(what)
  const last = found()
  fail(`${what}: not within ${limit / 1000} s${last ? ` (${last})` : ''}`)
}

// 各平台的部分

/** 包是什么：名字、版本、变体与程序。 */
function locate(path) {
  if (!windows) {
    const about = JSON.parse(execFileSync('plutil', ['-convert', 'json', '-o', '-', join(path, 'Contents/Info.plist')], { encoding: 'utf8' }))
    return {
      path, name: about.CFBundleDisplayName, version: about.CFBundleShortVersionString, identifier: about.CFBundleIdentifier,
      variant: about.AmaiInstanceVariant ?? '', programs: join(path, 'Contents/MacOS'),
    }
  }
  // 变体编在程序里，从外面只看得到产品的名字。
  const about = powershell(`$v = (Get-Item -LiteralPath '${join(path, 'Amai.exe')}').VersionInfo; "$($v.ProductName)|$($v.ProductVersion)"`)
  const [name, version] = about.split('|')
  return { path, name, version, variant: name.replace(/^Amai Test /, 'test-'), programs: path }
}

/** 像从访达里那样再打开一次：系统只通知正在运行的那个。 */
function reopen() {
  execFileSync('open', [installed.path])
}

/** 启动一个新的进程，不管有没有在运行的。 */
function launch(...args) {
  if (!windows) {
    // 经 LaunchServices：直接启动的进程会沿用终端的屏幕录制授权。
    execFileSync('open', ['-n', installed.path, ...(args.length ? ['--args', ...args] : [])])
  } else if (process.env.SESSIONNAME) {
    spawn(join(installed.path, 'Amai.exe'), args, { detached: true, stdio: 'ignore' }).unref()
  } else {
    // SSH 的会话没有桌面。计划任务直接启动程序，在已经登录的桌面上。
    const task = `amai-verify-${installed.variant}`
    const argument = args.length ? ` -Argument '${args.join(' ')}'` : ''
    powershell(`
      $action = New-ScheduledTaskAction -Execute '${join(installed.path, 'Amai.exe')}'${argument}
      $who = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\\$env:USERNAME" -LogonType Interactive -RunLevel Limited
      $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit 0
      Register-ScheduledTask -TaskName '${task}' -Action $action -Principal $who -Settings $settings -Force | Out-Null
      Start-ScheduledTask -TaskName '${task}'
      Unregister-ScheduledTask -TaskName '${task}' -Confirm:$false`)
  }
}

/** 从这个包里运行着的程序的进程号；给出名字时只有那一个，否则是应用与它的 Hub。 */
function running(name = '') {
  if (windows) {
    const listed = powershell(`Get-Process ${name || 'Amai, amai-hub'} -ErrorAction SilentlyContinue | Where-Object { $_.Path -like '${installed.programs}\\*' } | ForEach-Object Id`)
    return listed.split(/\s+/).filter(Boolean).map(Number)
  }
  const listed = execFileSync('ps', ['-axo', 'pid=,comm='], { encoding: 'utf8' }).split('\n')
  return listed.filter((line) => line.includes(`${installed.programs}/`) && (!name || line.endsWith(`/${name}`))).map((line) => Number.parseInt(line, 10))
}

/** macOS 的偏好不在数据目录里。Windows 的在。 */
function forgetPreferences() {
  if (!windows) execFileSync('sh', ['-c', 'defaults delete "$1" 2>/dev/null || true', 'sh', installed.identifier])
}

/** 这次检查留下的一切。只有测试实例的名字能走到这里。 */
function erase() {
  forgetPreferences()
  const left = [own.data, own.memory]
  if (!windows) {
    for (const place of ['WebKit', 'Caches', 'HTTPStorages']) left.push(join(homedir(), 'Library', place, installed.identifier))
  }
  for (const path of left) rmSync(path, { recursive: true, force: true, maxRetries: 20, retryDelay: 200 })
}

function powershell(script) {
  const encoded = Buffer.from(`$ProgressPreference='SilentlyContinue'; $ErrorActionPreference='Stop'; ${script}`, 'utf16le').toString('base64')
  return execFileSync('powershell', ['-NoProfile', '-NonInteractive', '-EncodedCommand', encoded], { encoding: 'utf8', windowsHide: true }).trim()
}
