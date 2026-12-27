//
// 检查脚本自己运行的 Amai Agent：在给出的数据目录里，只听回环地址，不碰用户的那一份，也不调用模型。各个检查脚本共用。
//
import { execFileSync, spawn } from 'node:child_process'
import { existsSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs'
import { createServer } from 'node:net'
import { join } from 'node:path'

import { sleep, until } from './report.mjs'

export class Agent {
  /**
   * `mock` 是它的模拟执行层（amai-agent 的 cmd/mock-acp），`runtime` 是装好的 ACPX：都给出时能对话。`remote` 时另外听一个经 TLS 与
   * 配对才能用的地址，像在另一台机器上。
   */
  constructor(program, home, { port, remote, mock, runtime } = {}) {
    Object.assign(this, { program, home, port, remote, mock, runtime })
  }

  /** 写好它的设置。还没有给出端口时找空着的。 */
  async prepare() {
    this.port ??= await freePort()
    if (this.remote === true) this.remote = await freePort()
    mkdirSync(this.home, { recursive: true, mode: 0o700 })
    const lines = [`[server]`, `listen = "127.0.0.1:${this.port}"`]
    if (this.remote) lines.push(`remote = "${this.address}"`)
    if (this.mock) {
      // 复制而不是链接：由系统的后台服务运行时，读用户文件夹里的文件要先问用户。
      execFileSync('cp', ['-Rc', this.runtime, join(this.home, 'runtime')])
      lines.unshift('default_backend = "one"', 'warm_ttl = "5s"')
      lines.push('[memory]', 'auto_extract = false', '[backends.one]', `argv = ["${this.mock}", "one"]`, `env = { MOCK_ACP_DIR = "${join(this.home, 'mock')}" }`)
    }
    writeFileSync(join(this.home, 'config.toml'), `${lines.join('\n')}\n`)
  }

  get address() {
    return `127.0.0.1:${this.remote}`
  }

  async start(environment = process.env) {
    this.log = ''
    this.process = spawn(this.program, ['--home', this.home, 'serve'], { env: environment, stdio: ['ignore', 'ignore', 'pipe'] })
    this.process.stderr.on('data', (chunk) => (this.log += chunk))
    let settings
    const isUp = async () => this.process.exitCode !== null || (settings = await this.get('/v1/settings').catch(() => undefined)) !== undefined
    await until(isUp, 30_000)
    if (!settings) throw new Error(`amai-agent did not start: ${this.log.trim().split('\n').at(-1)}`)
    return settings
  }

  /** 请它退出，返回退出码；不理会时强行结束。 */
  async stop() {
    const { process: running } = this
    if (!running) return 0
    this.process = undefined
    if (running.exitCode !== null) return running.exitCode
    const exited = new Promise((resolve) => running.on('exit', (code, signal) => resolve(code ?? signal)))
    running.kill('SIGTERM')
    const code = await Promise.race([exited, sleep(30_000).then(() => 'still running after 30 s')])
    if (typeof code === 'string') running.kill('SIGKILL')
    return code
  }

  /** 问它自己的接口。刚启动时还没有令牌，或者还不认得它。 */
  async get(path) {
    const token = readFileSync(join(this.home, 'credentials/api-token'), 'utf8').trim()
    const response = await fetch(`http://127.0.0.1:${this.port}${path}`, { headers: { Authorization: `Bearer ${token}` } })
    if (!response.ok) throw new Error(`amai-agent answered ${response.status} to ${path}`)
    return response.json()
  }

  /** 它显示给用户的验证码。 */
  async code() {
    return (await this.get('/v1/pairing')).at(-1).code
  }

  run(...args) {
    return execFileSync(this.program, ['--home', this.home, ...args], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'], timeout: 60_000 })
  }

  /** 由系统的后台服务运行着的那个进程；没有在运行时是 `undefined`。 */
  get service() {
    if (!existsSync(this.program)) return undefined
    try {
      // 没有装成服务时它以错误退出。
      const label = /com\.amai\.agent\S*/.exec(this.run('service', 'status'))?.[0]
      const printed = execFileSync('launchctl', ['print', `gui/${process.getuid()}/${label}`], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] })
      return Number(/pid = (\d+)/.exec(printed)?.[1]) || undefined
    } catch {
      return undefined
    }
  }
}

/** 回环地址上一个空着的端口。 */
export function freePort() {
  return new Promise((resolve, reject) => {
    const server = createServer().on('error', reject)
    server.listen(0, '127.0.0.1', () => {
      const { port } = server.address()
      server.close(() => resolve(port))
    })
  })
}
