#!/usr/bin/env node
//
// 检查 scripts/node/bundle-windows.mjs 打出的安装包：真的安装、升级、卸载一遍。在 Windows 上运行，要先登录到桌面，可以从 SSH 里。
//
//   AMAI_VARIANT=test-<名字> 打包之后：
//   node scripts\node\verify-bundle-windows.mjs ".build\node-test\Amai Test <名字>_0.5.0_x64-setup.exe" [--debug] [--pictures <目录>]
//
//   --debug             开发构建：二进制里有构建机器的路径，不算失败
//   --pictures <目录>   交给 verify-instance.mjs：把各窗口的样子存成 PNG
//
// 只接受测试的变体，它有自己的安装目录、数据、凭据与登录启动的登记；结束时全部清理掉。依次检查：
//   - 静默安装：文件、卸载的登记、开始菜单；程序是 64 位的，只依赖系统自带的库，编进去的是真正的界面；
//   - amai-hub、amai-mcp 的版本与联通（check-programs.mjs）；
//   - 应用本身能用（verify-instance.mjs：引导、各个窗口、三种语言、重新打开、退出）；
//   - 应用正在运行、外部的 Agent 正开着 amai-mcp 时再装一次：应用先正常退出，文件都换成新的，登录启动与数据都在；
//   - 卸载：程序、登记、快捷方式都没有了，数据还在。
//
import { execFileSync, spawn, spawnSync } from 'node:child_process'
import { createHash } from 'node:crypto'
import { appendFileSync, existsSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { basename, dirname, join, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { parseArgs } from 'node:util'

import { Installation, onDesktop, powershell } from './installation.mjs'
import { InstanceClient, contract, sleep } from './instance-client.mjs'

const root = join(dirname(fileURLToPath(import.meta.url)), '../..')
const { positionals, values: options } = parseArgs({
  allowPositionals: true, options: { debug: { type: 'boolean' }, pictures: { type: 'string' } },
})
const [, name, version] = /^(Amai Test [a-z0-9-]+)_(.+)_x64-setup\.exe$/.exec(basename(positionals[0] ?? '')) ?? []
if (process.platform !== 'win32' || positionals.length !== 1 || !name) {
  console.error('usage, on Windows: verify-bundle-windows.mjs "<...>\\Amai Test <name>_<version>_x64-setup.exe" [--debug] [--pictures <directory>]')
  process.exit(2)
}
const { HubPhase, NodeService, OpenAtLogin, RecordingState } = await contract('amai/node/v1/node_pb')

const setup = resolve(positionals[0])
const directory = join(process.env.LOCALAPPDATA, 'Programs', name)
const FILES = ['Amai.exe', 'ThirdPartyLicenses.txt', 'amai-hub.exe', 'amai-mcp.exe', 'uninstall.exe']
const MENU = join(process.env.APPDATA, 'Microsoft/Windows/Start Menu/Programs', `${name}.lnk`)
const RUN = 'HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\Run'
const UNINSTALL = `HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\${name}`
const OWN = `HKCU:\\Software\\Amai\\${name}`

let failures = 0
const step = (text) => console.log(`→ ${text}`)
const ok = (text) => console.log(`  ✓ ${text}`)
const fail = (text) => {
  failures += 1
  console.log(`  ✗ ${text}`)
}
const check = (holds, text, found = '') => (holds ? ok(text) : fail(`${text}${found === '' ? '' : `: ${found}`}`))
const same = (text, found, expected) => check(JSON.stringify(found) === JSON.stringify(expected), text, `${JSON.stringify(found)}, expected ${JSON.stringify(expected)}`)

if (existsSync(directory) || registry(UNINSTALL)) {
  console.error(`✗ ${name} is already installed; uninstall it first`)
  process.exit(2)
}
let installed
let agent
const work = mkdtempSync(join(tmpdir(), 'amai-verify-'))
try {
  await verify()
} catch (error) {
  fail(error.message)
} finally {
  agent?.kill()
  if (existsSync(join(directory, 'uninstall.exe'))) onDesktop(join(directory, 'uninstall.exe'), ['/S'], { wait: true })
  await until(() => !existsSync(directory), 60_000)
  if (installed) {
    for (let waited = 0; installed.running().length > 0 && waited < 60; waited += 1) await sleep(500)
    installed.erase()
  }
  rmSync(work, { recursive: true, force: true })
}
console.log(failures === 0 ? `✓ ${basename(setup)} installs, upgrades and uninstalls` : `✗ ${failures} check(s) failed`)
process.exit(failures > 0 ? 1 : 0)

async function verify() {
  step(`installing ${name} ${version}`)
  const signature = powershell(`(Get-AuthenticodeSignature -LiteralPath '${setup}').Status`)
  console.log(`    signature: ${signature}`)
  same('the installer finished', install(), 0)
  same('the files', readdirSync(directory).sort(), FILES)
  installed = new Installation(directory)
  same('Amai.exe says what it is', [installed.name, installed.version], [name, version])
  check(!existsSync(join(process.env.LOCALAPPDATA, name)), 'nothing was left where the data would go')
  const entry = registry(UNINSTALL) ?? {}
  same('Windows lists it as an installed app', [entry.DisplayName, entry.DisplayVersion, entry.Publisher, entry.UninstallString], [name, version, 'Amai', `"${join(directory, 'uninstall.exe')}"`])
  check(opens(MENU, join(directory, 'Amai.exe')), 'the Start menu opens it')

  step('the programs')
  for (const program of ['Amai.exe', 'amai-hub.exe', 'amai-mcp.exe']) inspect(program)
  const app = readFileSync(join(directory, 'Amai.exe'))
  const dist = join(root, 'src/node/ui/dist')
  // Tauri 以从根开始的路径为键。
  const pages = readdirSync(dist, { recursive: true, withFileTypes: true }).filter((entry) => entry.isFile())
    .map((entry) => join(entry.parentPath, entry.name).slice(dist.length).replaceAll('\\', '/'))
  const missing = pages.filter((page) => !app.includes(page))
  check(pages.length > 0 && missing.length === 0, `the interface in src/node/ui/dist is embedded (${pages.length} files)`, missing.slice(0, 3).join(', '))
  check(!app.includes('/demo.js'), 'no test pages')
  const licenses = readFileSync(join(directory, 'ThirdPartyLicenses.txt'), 'utf8')
  const unmentioned = ['tauri 2', 'react 19', 'modernc.org/sqlite', 'The Rust standard library', 'The Go standard library', 'WebView2', 'NSIS'].filter((text) => !licenses.includes(text))
  check(unmentioned.length === 0, 'third-party licenses', `no mention of ${unmentioned.join(', ')}`)
  script('check-programs.mjs', directory, version)

  step('the app itself')
  script('verify-instance.mjs', directory, ...(options.pictures ? ['--pictures', resolve(options.pictures)] : []))

  const contents = hashes()
  await whileInUse('installing over it', async (node) => {
    same('the installer finished', install(), 0)
    same('every file is the new one', hashes(), contents)
    same('it still opens at login', registry(RUN)?.[name], `"${join(directory, 'Amai.exe')}" --background`)
    check(opens(MENU, join(directory, 'Amai.exe')), 'the Start menu opens it')
    installed.launch('--background')
    const { status } = await connected(node())
    check(!status.onboardingRequired && status.recording.state === RecordingState.PAUSED, 'the new one starts and continues with the data')
  })

  await whileInUse('uninstalling it', async () => {
    onDesktop(join(directory, 'uninstall.exe'), ['/S'], { wait: true })
    // 卸载程序把自己复制到临时目录再运行，原来的进程立即结束。
    check(await until(() => !existsSync(directory), 60_000), 'the programs are gone', existsSync(directory) ? readdirSync(directory).join(', ') : '')
    check(!existsSync(MENU) && !existsSync(join(desktop(), `${name}.lnk`)), 'the shortcuts are gone')
    check(!registry(UNINSTALL) && !registry(OWN) && !registry(RUN)?.[name], 'the registry entries are gone')
    check(existsSync(join(installed.data, 'host')) && readdirSync(join(installed.data, 'host')).some((file) => file.endsWith('.sqlite')), 'the data is still there')
  })
}

/** 应用正在运行、登记了登录启动、外部的 Agent 也开着 amai-mcp 时做一件事。 */
async function whileInUse(what, act) {
  step(`${what} while it is in use`)
  // 尾部多一个字节不影响运行，看得出文件有没有换掉。
  for (const file of FILES) if (file !== 'uninstall.exe') appendFileSync(join(directory, file), '\0')
  let app = new InstanceClient(installed.data)
  installed.launch('--background')
  const node = app.client(NodeService)
  const { status } = await connected(node)
  await node.setRecording({ recording: false })
  if (status.onboardingRequired) await node.finishOnboarding({})
  await node.updatePreferences({ openAtLogin: true })
  same('it opens at login', OpenAtLogin[(await node.getPreferences({})).preferences.openAtLogin], 'ON')

  // 没有 Hub 可连也会一直等标准输入。它另外启动了一个 amai-hub。
  const token = join(work, 'agent.token')
  writeFileSync(token, 'not-a-token')
  agent = spawn(join(directory, 'amai-mcp.exe'), ['--client', 'verify', '--token-file', token, '--hub-binary', join(directory, 'amai-hub.exe')], {
    env: { ...process.env, AMAI_MCP_URL: 'http://127.0.0.1:9/mcp' }, stdio: ['pipe', 'ignore', 'ignore'], windowsHide: true,
  })
  await sleep(1000)
  check(agent.exitCode === null, 'an agent keeps amai-mcp open')

  const stops = () => (readFileSync(join(installed.data, 'logs/host.log'), 'utf8').match(/"msg":"hub stopped"/g) ?? []).length
  const before = stops()
  await act(() => {
    app = new InstanceClient(installed.data)
    return app.client(NodeService)
  })
  check(stops() > before, 'the app quit first and its Hub stopped cleanly')
  check(agent.exitCode === null, 'the agent was left alone')
  agent.stdin.end()
  await until(() => agent.exitCode !== null, 10_000)
  if (existsSync(directory)) {
    await app.quit()
    await until(() => installed.running().length === 0, 30_000)
  }
}

async function connected(node) {
  for (const deadline = Date.now() + 120_000; Date.now() < deadline; await sleep(300)) {
    const answer = await node.getStatus({})
    if (answer.status.hub?.phase === HubPhase.CONNECTED) return answer
  }
  throw new Error('the Hub is not connected after 120 s')
}

async function until(holds, limit) {
  for (const deadline = Date.now() + limit; Date.now() < deadline; await sleep(200)) if (holds()) return true
  return holds()
}

function install() {
  const started = Date.now()
  const code = onDesktop(setup, ['/S'], { wait: true })
  console.log(`    after ${((Date.now() - started) / 1000).toFixed(1)} s`)
  return code
}

/** 另一个脚本的每一行都照原样打印；它失败时这里也失败。 */
function script(file, ...args) {
  const { status } = spawnSync(process.execPath, ['--no-warnings', join(root, 'scripts/node', file), ...args], { stdio: ['ignore', 'inherit', 'inherit'] })
  if (status !== 0) fail(`${file} failed`)
}

function hashes() {
  return FILES.filter((file) => file !== 'uninstall.exe').map((file) => createHash('sha256').update(readFileSync(join(directory, file))).digest('hex').slice(0, 16))
}

/** 一个注册表键下的值；没有这个键时是 null。 */
function registry(key) {
  return JSON.parse(powershell(`if (Test-Path -LiteralPath '${key}') { Get-ItemProperty -LiteralPath '${key}' | Select-Object * -ExcludeProperty PS* | ConvertTo-Json -Compress } else { 'null' }`) || '{}')
}

/** 快捷方式是不是打开这个程序：文件里原样写着它的路径。 */
function opens(shortcut, program) {
  const content = existsSync(shortcut) ? readFileSync(shortcut) : Buffer.alloc(0)
  return ['latin1', 'utf16le'].some((encoding) => content.includes(Buffer.from(program, encoding)))
}

function desktop() {
  return powershell(`[Environment]::GetFolderPath('Desktop')`)
}

/** 64 位、有没有控制台、依赖哪些库、有没有留下构建机器的路径。 */
function inspect(program) {
  const image = readFileSync(join(directory, program))
  const header = image.readUInt32LE(0x3c)
  const optional = header + 24
  const sections = Array.from({ length: image.readUInt16LE(header + 6) }, (_, index) => optional + image.readUInt16LE(header + 20) + index * 40)
  const at = (address) => {
    const section = sections.find((section) => address >= image.readUInt32LE(section + 12) && address < image.readUInt32LE(section + 12) + image.readUInt32LE(section + 16))
    return address - image.readUInt32LE(section + 12) + image.readUInt32LE(section + 20)
  }
  const libraries = []
  // 数据目录里的导入表与延迟导入表：第几项、每条多长、名字的地址在哪里。
  for (const [index, length, name] of [[1, 20, 12], [13, 32, 4]]) {
    const table = image.readUInt32LE(optional + 112 + index * 8)
    for (let entry = table && at(table); entry && image.readUInt32LE(entry + name) !== 0; entry += length) {
      const text = at(image.readUInt32LE(entry + name))
      libraries.push(image.toString('latin1', text, image.indexOf(0, text)).toLowerCase())
    }
  }
  check(image.readUInt16LE(header + 4) === 0x8664, `${program} is a 64-bit program`)
  const isWindowed = image.readUInt16LE(optional + 68) === 2
  same(program === 'Amai.exe' ? `${program} opens no console` : `${program} is a console program`, isWindowed, program === 'Amai.exe')
  // 名字相同的库在这台机器上可能是别的软件装的：C++ 运行时就不随系统提供。
  const system = (library) => /^(api|ext)-ms-win-/.test(library) || (existsSync(join(process.env.SystemRoot, 'System32', library)) && !/^(vcruntime|msvcp|vccorlib|concrt|mfc)\d/.test(library))
  const outside = libraries.filter((library) => !system(library))
  check(libraries.length > 0 && outside.length === 0, `${program} needs only what comes with Windows (${libraries.length} libraries)`, outside.join(', '))
  const paths = [...new Set(image.toString('latin1').match(/[A-Z]:[\\/]Users[\\/][\w.-]+/gi))]
  if (paths.length === 0) ok(`${program} contains no local paths`)
  else if (options.debug) console.log(`  · ${program} contains local paths (debug build)`)
  else fail(`${program} contains local paths: ${paths.slice(0, 3).join(', ')}`)
}
