//
// 一份装好的应用：它是什么，怎样启动，有哪些进程在运行，数据在哪里。macOS 上是 .app，Windows 上是安装目录。验证脚本共用，
// 数据与清理只用于测试实例（AMAI_VARIANT=test-<名字>）。
//
import { execFileSync, spawn, spawnSync } from 'node:child_process'
import { createHash, randomUUID } from 'node:crypto'
import { existsSync, readFileSync, rmSync } from 'node:fs'
import { homedir } from 'node:os'
import { join } from 'node:path'

const windows = process.platform === 'win32'

export class Installation {
  constructor(path) {
    this.path = path
    if (windows) {
      this.programs = path
      // 变体编在程序里，从外面只看得到产品的名字。
      const about = powershell(`$v = (Get-Item -LiteralPath '${join(path, 'Amai.exe')}').VersionInfo; "$($v.ProductName)|$($v.ProductVersion)"`)
      ;[this.name, this.version] = about.split('|')
      this.variant = { Amai: 'official', 'Amai Dev': 'dev' }[this.name] ?? this.name.replace(/^Amai Test /, 'test-')
    } else {
      this.programs = join(path, 'Contents/MacOS')
      const about = JSON.parse(execFileSync('plutil', ['-convert', 'json', '-o', '-', join(path, 'Contents/Info.plist')], { encoding: 'utf8' }))
      this.name = about.CFBundleDisplayName
      this.version = about.CFBundleShortVersionString
      this.identifier = about.CFBundleIdentifier
      this.variant = about.AmaiInstanceVariant ?? 'official'
    }
    this.isTest = /^test-[a-z0-9-]{1,24}$/.test(this.variant)
  }

  /** 与 src/node/core/src/instance.rs 相同。 */
  get data() {
    this.#onlyTest()
    return join(windows ? process.env.LOCALAPPDATA : join(homedir(), 'Library/Application Support'), this.variant.replace('test-', 'Amai-Test-'))
  }

  /** 像用户那样再打开一次。macOS 只通知正在运行的那个，不启动新的进程；Windows 总是启动一个新的。 */
  reopen() {
    if (windows) this.launch()
    else execFileSync('open', [this.path])
  }

  /** 启动一个新的进程，不管有没有在运行的。 */
  launch(...args) {
    // macOS 上经 LaunchServices：直接启动的进程会沿用终端的屏幕录制授权。
    if (!windows) execFileSync('open', ['-n', this.path, ...(args.length ? ['--args', ...args] : [])])
    else onDesktop(join(this.path, 'Amai.exe'), args)
  }

  /** 从这份安装里运行着的程序的进程号；给出名字时只有那一个，否则是应用与它的 Hub。 */
  running(name = '') {
    if (windows) {
      const listed = powershell(`Get-Process ${name || 'Amai, amai-hub'} -ErrorAction SilentlyContinue | Where-Object { $_.Path -like '${this.programs}\\*' } | ForEach-Object Id`)
      return listed.split(/\s+/).filter(Boolean).map(Number)
    }
    const listed = execFileSync('ps', ['-axo', 'pid=,comm='], { encoding: 'utf8' }).split('\n')
    return listed.filter((line) => line.includes(`${this.programs}/`) && (!name || line.endsWith(`/${name}`))).map((line) => Number.parseInt(line, 10))
  }

  /** macOS 的偏好不在数据目录里；Windows 的在。 */
  forgetPreferences() {
    this.#onlyTest()
    if (!windows) execFileSync('sh', ['-c', 'defaults delete "$1" 2>/dev/null || true', 'sh', this.identifier])
  }

  /** 它登录 Hub 用的密钥，自己的 Hub 与配对过的各一把，还有配对过的 Agent 给它的令牌，在系统的凭据存储里：macOS 的钥匙串，Windows 的凭据管理器（从 SSH 里碰不到）。 */
  forgetDeviceKeys() {
    this.#onlyTest()
    const service = `${this.name} Host Client`
    if (windows) {
      // 与 src/node/core/src/instance.rs 的 pipe_name 相同。
      const digest = createHash('sha256').update(join(this.data, 'host').toLowerCase()).digest('hex')
      const accounts = [`\\\\.\\pipe\\amai-hub-${digest.slice(0, 16)}`]
      const preferences = join(this.data, 'preferences.json')
      const paired = existsSync(preferences) && JSON.parse(readFileSync(preferences, 'utf8')).hostRemoteFingerprint
      if (paired) accounts.push(paired)
      for (const account of accounts) onDesktop('cmdkey.exe', [`"/delete:${service}:${account}"`], { wait: true })
    } else for (const one of [service, `${this.identifier}.agent`]) {
      while (spawnSync('security', ['delete-generic-password', '-s', one], { stdio: 'ignore' }).status === 0);
    }
  }

  /** 装在这台机器上的 Amai Agent 的数据目录，与 src/node/core/src/instance.rs 相同。 */
  get agentHome() {
    this.#onlyTest()
    return join(homedir(), `.amai-agent-${this.variant}`)
  }

  /** 停掉装在这台机器上的 Agent（它由系统的后台服务运行，不随应用退出），连同它的数据删掉。 */
  forgetAgent() {
    const program = join(this.agentHome, 'bin/amai-agent')
    if (existsSync(program)) spawnSync(program, ['--home', this.agentHome, 'service', 'uninstall'], { stdio: 'ignore', timeout: 60_000 })
    // 执行层的进程不随 Agent 退出，过几秒才自己结束，其间还会把目录建回来。
    const isInUse = () => !windows && execFileSync('ps', ['-axEo', 'pid=,command='], { encoding: 'utf8', maxBuffer: 1 << 26 }).includes(`${this.agentHome}/`)
    for (let waited = 0; waited < 100 && isInUse(); waited += 1) Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 200)
    rmSync(this.agentHome, { recursive: true, force: true, maxRetries: 20, retryDelay: 200 })
  }

  /** 删掉这个测试实例运行时留下的一切。 */
  erase() {
    this.forgetPreferences()
    this.forgetDeviceKeys()
    this.forgetAgent()
    const left = [this.data, join(homedir(), `.amai-${this.variant}`)]
    if (!windows) {
      for (const place of ['WebKit', 'Caches', 'HTTPStorages']) left.push(join(homedir(), 'Library', place, this.identifier))
      // 偏好删掉之后，系统还留着一个空的文件。
      left.push(join(homedir(), 'Library/Preferences', `${this.identifier}.plist`))
    }
    for (const path of left) rmSync(path, { recursive: true, force: true, maxRetries: 20, retryDelay: 200 })
  }

  #onlyTest() {
    if (!this.isTest) throw new Error(`${this.path} is not a test instance`)
  }
}

/** 运行一段 PowerShell，返回标准输出；出错时抛出，说明是它给出的那一句。 */
export function powershell(script) {
  const whole = `$ProgressPreference = 'SilentlyContinue'; $ErrorActionPreference = 'Stop'; [Console]::OutputEncoding = [Text.Encoding]::UTF8
    try { ${script}
      exit 0 } catch { [Console]::Error.WriteLine($_); exit 1 }`
  const encoded = Buffer.from(whole, 'utf16le').toString('base64')
  const { status, stdout, stderr } = spawnSync('powershell', ['-NoProfile', '-NonInteractive', '-EncodedCommand', encoded], { encoding: 'utf8', windowsHide: true })
  if (status !== 0) throw new Error(`PowerShell: ${stderr.trim() || `exit code ${status}`}`)
  return stdout.trim()
}

/**
 * Windows：在已经登录的桌面上运行一个程序。`wait` 时等它结束，返回退出码。
 *
 * SSH 的会话没有桌面，从那里经计划任务直接启动，与用户双击一样不带管理员权限。
 */
export function onDesktop(program, args = [], { wait = false } = {}) {
  if (process.env.SESSIONNAME) {
    if (wait) return spawnSync(program, args, { stdio: 'ignore' }).status
    return void spawn(program, args, { detached: true, stdio: 'ignore' }).unref()
  }
  const task = `amai-verify-${randomUUID()}`
  const argument = args.length ? ` -Argument '${args.join(' ')}'` : ''
  // 不写优先级时，计划任务启动的程序比用户打开的低一级。267009 是正在运行，267011 是还没有开始。
  const result = powershell(`
    $action = New-ScheduledTaskAction -Execute '${program}'${argument}
    $user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    $who = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit 0 -Priority 5
    Register-ScheduledTask -TaskName '${task}' -Action $action -Principal $who -Settings $settings | Out-Null
    try {
      Start-ScheduledTask -TaskName '${task}'
      do { Start-Sleep -Milliseconds 200; $code = (Get-ScheduledTaskInfo -TaskName '${task}').LastTaskResult } while (${wait ? '$code -in 267009, 267011' : '$code -eq 267011'})
      $code
    } finally { Unregister-ScheduledTask -TaskName '${task}' -Confirm:$false }`)
  return wait ? Number(result) : undefined
}
