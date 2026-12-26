//
// bundle-windows.mjs 打出的一个安装包：静默地安装与卸载，看系统里的登记。检查安装与升级的脚本共用，只用于测试的变体。
//
import { existsSync, readFileSync } from 'node:fs'
import { basename, join, resolve } from 'node:path'

import { Installation, onDesktop, powershell } from './installation.mjs'
import { until } from './report.mjs'

const CURRENT_VERSION = 'HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion'

export class Setup {
  constructor(path) {
    this.path = resolve(path)
    const [, name, version] = /^(Amai Test [a-z0-9-]+)_(.+)_x64-setup\.exe$/.exec(basename(path)) ?? []
    if (!name) throw new Error(`${path} is not the installer of a test variant; package one with AMAI_VARIANT=test-<name>`)
    this.name = name
    this.version = version
    this.directory = join(process.env.LOCALAPPDATA, 'Programs', name)
    this.menu = join(process.env.APPDATA, 'Microsoft/Windows/Start Menu/Programs', `${name}.lnk`)
  }

  /** 返回安装程序的退出码。 */
  install() {
    const started = Date.now()
    const code = onDesktop(this.path, ['/S'], { wait: true })
    console.log(`    after ${((Date.now() - started) / 1000).toFixed(1)} s`)
    return code
  }

  /** 返回程序是不是都不在了。卸载程序把自己复制到临时目录再运行，原来的进程立即结束，所以要等。 */
  async uninstall() {
    const program = join(this.directory, 'uninstall.exe')
    if (existsSync(program)) onDesktop(program, ['/S'], { wait: true })
    return until(() => !existsSync(this.directory), 60_000)
  }

  get installation() {
    return new Installation(this.directory)
  }

  get isInstalled() {
    return existsSync(this.directory) || this.entry !== null
  }

  /** "已安装的应用"里的登记。 */
  get entry() {
    return registry(`${CURRENT_VERSION}\\Uninstall\\${this.name}`)
  }

  /** 安装程序自己记下的。 */
  get record() {
    return registry(`HKCU:\\Software\\Amai\\${this.name}`)
  }

  /** 登录时运行的命令。 */
  get loginCommand() {
    return registry(`${CURRENT_VERSION}\\Run`)?.[this.name]
  }

  get desktopShortcut() {
    return join(powershell(`[Environment]::GetFolderPath('Desktop')`), `${this.name}.lnk`)
  }

  /** 快捷方式是不是打开装好的应用：文件里原样写着它的路径。 */
  isShortcut(path) {
    const content = existsSync(path) ? readFileSync(path) : Buffer.alloc(0)
    return ['latin1', 'utf16le'].some((encoding) => content.includes(Buffer.from(join(this.directory, 'Amai.exe'), encoding)))
  }

  /** 卸载，并删掉这个测试实例留下的一切。 */
  async erase(installed) {
    await this.uninstall()
    if (!installed) return
    await until(() => installed.running().length === 0, 30_000)
    installed.erase()
  }
}

/** 一个注册表键下的值；没有这个键时是 null。 */
function registry(key) {
  return JSON.parse(powershell(`if (Test-Path -LiteralPath '${key}') { Get-ItemProperty -LiteralPath '${key}' | Select-Object * -ExcludeProperty PS* | ConvertTo-Json -Compress } else { 'null' }`) || '{}')
}
