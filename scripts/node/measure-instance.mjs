#!/usr/bin/env node
//
// 量一份打好的应用：装好之后多大，多久起来，没有窗口、打开主窗口、关掉之后各占多少内存与 CPU。主程序、Hub 与网页视图的进程分开算。
// 只用测试实例（见 verify-instance.mjs），全程暂停。结果受机器上别的负载影响：在空闲时运行，与同一台机器上的结果比较。
//
// 用法：measure-instance.mjs <应用> [--seconds 60]
//
//   --seconds   每一种情形量多久 CPU，缺省 60。之前先等 20 秒，让启动时的工作做完
//
// 内存：macOS 是活动监视器里的"内存"（physical footprint），Windows 是任务管理器里的"内存"（专用工作集）。
// CPU：这段时间里用掉的处理器时间，占一个核心的百分之几。
//
import { execFileSync } from 'node:child_process'
import { existsSync, readdirSync, rmSync, statSync } from 'node:fs'
import { join, resolve } from 'node:path'
import { parseArgs } from 'node:util'

import { Installation, onDesktop, powershell } from './installation.mjs'
import { InstanceClient } from './instance-client.mjs'
import { sleep, step, until } from './report.mjs'

const { positionals, values: options } = parseArgs({ allowPositionals: true, options: { seconds: { type: 'string', default: '60' } } })
if (positionals.length !== 1) {
  console.error('usage: measure-instance.mjs <app> [--seconds 60]')
  process.exit(2)
}
const windows = process.platform === 'win32'
const installed = new Installation(resolve(positionals[0]))
if (!installed.isTest || existsSync(installed.data)) {
  console.error(installed.isTest ? `✗ ${installed.data} already exists` : `✗ ${positionals[0]} is not a test instance`)
  process.exit(2)
}
const seconds = Number(options.seconds)
/** 应用起来之前就有的网页进程，不是它的。Windows 上看命令行就分得出来。 */
const others = windows ? new Set() : new Set(webKitProcesses())

try {
  await measure()
} finally {
  if (installed.running('Amai').length > 0) await quit()
  installed.erase()
}

async function measure() {
  step(`${installed.name} ${installed.version}`)
  console.log(`    installed: ${megabytes(size(installed.path))} MB`)
  for (const name of readdirSync(installed.programs)) {
    const file = join(installed.programs, name)
    if (statSync(file).isFile()) console.log(`      ${name}: ${megabytes(statSync(file).size)} MB`)
  }

  step('starting')
  let app = new InstanceClient(installed.data)
  // 第一次要建数据库，系统也要检查没有见过的程序。
  for (const what of ['the first time', 'again', 'again', 'again']) {
    const from = Date.now()
    installed.launch('--background')
    await app.look()
    const answered = Date.now() - from
    await app.setUpPaused()
    const connected = Date.now() - from
    const opening = Date.now()
    await app.open('main')
    while (!(await app.look()).windows.some(({ page, visible, content }) => page === 'main' && visible && content?.text > 0)) await sleep(10)
    console.log(`    ${what}: it answers after ${answered} ms, its Hub is connected after ${connected} ms, a window has its content ${Date.now() - opening} ms after it was asked for`)
    await quit()
    app = new InstanceClient(installed.data)
  }

  // 有人检查时它不停地看有没有新的请求，量 CPU 时不要这一项。
  rmSync(join(installed.data, 'verify'), { recursive: true })
  installed.launch('--background')
  await report('no window')
  installed.reopen()
  await report('the main window is open')
  await quit()

  app = new InstanceClient(installed.data)
  installed.launch('--background')
  await app.connected()
  await app.open('main')
  await sleep(10_000)
  await app.close('main')
  await report('the main window was closed')
  await app.open('assistant')
  await report('the assistant is open')
}

/** 请它退出：没有人检查时它不回答，用系统的办法。 */
async function quit() {
  if (windows) onDesktop(join(installed.programs, 'Amai.exe'), ['--quit'], { wait: true })
  else for (const pid of installed.running('Amai')) process.kill(pid, 'SIGTERM')
  if (!(await until(() => installed.running().length === 0, 40_000))) throw new Error('the app does not quit')
}

async function report(what) {
  await sleep(20_000)
  step(what)
  const before = new Map(processes().map((found) => [found.pid, found]))
  const from = Date.now()
  await sleep(seconds * 1000)
  const passed = (Date.now() - from) / 1000
  const rows = new Map()
  for (const { kind, pid, memory, cpu } of processes()) {
    const row = rows.get(kind) ?? { count: 0, memory: 0, cpu: 0 }
    row.count += 1
    row.memory += memory
    row.cpu += cpu - (before.get(pid)?.cpu ?? 0)
    rows.set(kind, row)
  }
  const line = (name, { memory, cpu }) => console.log(`    ${name.padEnd(28)} ${megabytes(memory).padStart(7)} MB   ${((cpu / passed) * 100).toFixed(2).padStart(6)} % CPU`)
  const total = { memory: 0, cpu: 0 }
  for (const [kind, row] of rows) {
    line(row.count > 1 ? `${kind} (${row.count})` : kind, row)
    total.memory += row.memory
    total.cpu += row.cpu
  }
  line('together', total)
}

/** 应用、它的 Hub 与它的网页进程：内存（字节）与到现在用掉的处理器时间（秒）。 */
function processes() {
  return windows ? windowsProcesses() : macProcesses()
}

function macProcesses() {
  const kinds = new Map([...installed.running('Amai').map((pid) => [pid, 'Amai']), ...installed.running('amai-hub').map((pid) => [pid, 'amai-hub'])])
  for (const pid of webKitProcesses()) if (!others.has(pid)) kinds.set(pid, 'web view')
  const pids = [...kinds.keys()]
  const units = { B: 1, K: 1 << 10, M: 1 << 20, G: 1 << 30 }
  const memory = new Map()
  const top = execFileSync('top', ['-l', '1', '-stats', 'pid,mem', ...pids.flatMap((pid) => ['-pid', `${pid}`])], { encoding: 'utf8' })
  for (const [, pid, amount, unit] of top.matchAll(/^(\d+)\s+(\d+)([BKMG])/gm)) memory.set(Number(pid), Number(amount) * units[unit])
  const times = execFileSync('ps', ['-o', 'pid=,time=', '-p', pids.join(',')], { encoding: 'utf8' })
  return [...times.matchAll(/^\s*(\d+)\s+(?:(\d+):)?(\d+):([\d.]+)$/gm)].map(([, pid, hours = 0, minutes, rest]) => ({
    kind: kinds.get(Number(pid)), pid: Number(pid), memory: memory.get(Number(pid)) ?? 0, cpu: Number(hours) * 3600 + Number(minutes) * 60 + Number(rest),
  }))
}

/** 系统的 WebKit 的进程。它们由系统启动，看不出属于哪个应用；测试用的浏览器自带另一份 WebKit，不在内。 */
function webKitProcesses() {
  const listed = execFileSync('ps', ['-axo', 'pid=,comm='], { encoding: 'utf8' }).split('\n')
  return listed.filter((line) => line.includes('/System/Library/Frameworks/WebKit.framework/')).map((line) => Number.parseInt(line, 10))
}

function windowsProcesses() {
  const found = powershell(`
    $mine = Get-CimInstance Win32_Process -Filter "Name='Amai.exe' OR Name='amai-hub.exe' OR Name='msedgewebview2.exe'" |
      Where-Object { $_.ExecutablePath -like '${installed.programs}\\*' -or $_.CommandLine -like '*${installed.data}\\webview*' }
    $filter = ($mine | ForEach-Object { "IDProcess=$($_.ProcessId)" }) -join ' OR '
    $memory = @{}
    Get-CimInstance Win32_PerfRawData_PerfProc_Process -Filter $filter | ForEach-Object { $memory[[int]$_.IDProcess] = $_.WorkingSetPrivate }
    ConvertTo-Json -Compress @($mine | ForEach-Object { @{ kind = $_.Name; pid = $_.ProcessId; memory = $memory[[int]$_.ProcessId]; cpu = ($_.KernelModeTime + $_.UserModeTime) / 1e7 } })`)
  const kinds = { 'Amai.exe': 'Amai', 'amai-hub.exe': 'amai-hub', 'msedgewebview2.exe': 'web view' }
  return JSON.parse(found).map(({ kind, ...rest }) => ({ kind: kinds[kind], ...rest }))
}

function size(path) {
  if (!statSync(path).isDirectory()) return statSync(path).size
  return readdirSync(path).reduce((sum, name) => sum + size(join(path, name)), 0)
}

function megabytes(bytes) {
  return (bytes / (1 << 20)).toFixed(1)
}
