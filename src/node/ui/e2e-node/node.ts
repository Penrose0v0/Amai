/** 启动真的 Node（`amai-node-probe serve`），它自己启动并监管一个真的 Hub。每个测试一份，结束时都停下。 */
import { execFileSync, spawn, type ChildProcess } from 'node:child_process'
import { once } from 'node:events'
import { mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { createServer, type AddressInfo } from 'node:net'
import { tmpdir } from 'node:os'
import { join, resolve } from 'node:path'
import { createInterface } from 'node:readline'
import { expect, test as base, type Locator, type Page } from '@playwright/test'

/** 与 package.json 里的 `e2e:node` 相同。 */
const PAGES = resolve(import.meta.dirname, '../node_modules/.cache/ui-dev')

function program(variable: string): string {
  const path = process.env[variable]
  if (!path) throw new Error(`${variable} is not set (see playwright.node.config.ts)`)
  return resolve(path)
}

export interface NodeOptions {
  /** 像早就在用的用户那样打开：没有引导，马上开始记录。缺省是第一次打开。 */
  record?: boolean
  /** 设备的名称。 */
  name?: string
  /** 系统的地区与写时刻的格式（`GB`、`HH:mm`）。缺省是没有设置，不随运行测试的电脑变。 */
  region?: [code: string, timeFormat: string]
  /** 第一次打开之前就在偏好文件里的内容。 */
  preferences?: Record<string, unknown>
  /** 另外给 Hub 的参数，以空格分开。 */
  hubArguments?: string
  /** 合成的桌面多久写下一行（毫秒），缺省 4 秒；写 9 行换一个应用。 */
  pace?: number
}

/** 检索的条件与结果里用到的部分（`amai.v1.SearchObservationsRequest` 与 `ObservationHit`）。 */
export interface ObservationQuery {
  fromTime?: string
  keywords?: string
  windowTitle?: string
}

interface ObservationHit {
  appName: string
  windowTitle?: string
  excerpt?: string
}

export class RunningNode {
  private process: ChildProcess | undefined
  private address = ''
  private token = ''
  private readonly directory = mkdtempSync(join(tmpdir(), 'amai-ui-node-'))
  /** 选择文件夹时系统总是给出它。 */
  readonly documents = join(this.directory, 'home', 'Documents')
  /** Hub 的主数据库、日志与凭据都在这里。 */
  readonly store = join(this.directory, 'Amai', process.platform === 'win32' ? 'host' : 'store')

  constructor(
    private readonly page: Page,
    private readonly options: NodeOptions,
  ) {
    if (options.preferences) writeFileSync(join(this.directory, 'preferences.json'), JSON.stringify(options.preferences))
  }

  async start(): Promise<void> {
    const { record, name, region, hubArguments, pace } = this.options
    const options = { name, region: region?.[0], 'time-format': region?.[1], 'hub-arguments': hubArguments, pace }
    const given = Object.entries(options).filter(([, value]) => value !== undefined)
    const switches = [...(record ? ['--record'] : []), ...given.flatMap(([option, value]) => [`--${option}`, String(value)])]
    this.process = spawn(program('AMAI_NODE_PROBE'), ['serve', '--dir', this.directory, '--hub-bin', program('AMAI_HUB_BIN'), '--assets', PAGES, ...switches], {
      stdio: ['ignore', 'pipe', 'inherit'],
    })
    for await (const line of createInterface(this.process.stdout!)) {
      const { address, token } = JSON.parse(line) as { address: string; token: string }
      Object.assign(this, { address, token })
      return
    }
    throw new Error('the node did not start')
  }

  /** 退出应用，收尾之后才返回。 */
  async quit(): Promise<void> {
    const { process } = this
    this.process = undefined
    if (!process || process.exitCode !== null) return
    const exited = once(process, 'exit')
    await this.act('/quit')
    await exited
  }

  /** 浏览器里没有快捷键与托盘，用请求代替。 */
  private async act(path: string): Promise<void> {
    const response = await fetch(this.address + path, { method: 'POST', headers: { authorization: `Bearer ${this.token}` } })
    expect(response.status, path).toBe(204)
  }

  /** 像从系统的菜单里那样打开一个窗口。 */
  async open(entry: string): Promise<Page> {
    await this.page.goto('about:blank')
    await this.page.goto(`${this.address}/${entry}#token=${this.token}`)
    return this.page
  }

  /** 按快捷键唤出助手面板：先读好正在看的窗口与选中的文字，再显示。 */
  async summonAssistant(): Promise<Page> {
    await this.act('/panel/open')
    return this.open('assistant.html')
  }

  /** 调用 Hub 的一个方法（JSON 编码），用来写好只有模型才会写的内容。 */
  async call(method: string, request: object): Promise<unknown> {
    const headers = { authorization: `Bearer ${this.token}`, 'content-type': 'application/json' }
    const ask = () => fetch(`${this.address}/${method}`, { method: 'POST', headers, body: JSON.stringify(request) })
    let response = await ask()
    // 刚打开时 Node 先起来，过一会儿才连上 Hub。
    for (let waited = 0; response.status === 503 && waited < 100; waited += 1) {
      await new Promise((resolve) => setTimeout(resolve, 100))
      response = await ask()
    }
    const answer = await response.text()
    expect(response.status, answer).toBe(200)
    return JSON.parse(answer)
  }

  async search(query: ObservationQuery): Promise<ObservationHit[]> {
    const answer = await this.call('amai.v1.ObservationService/SearchObservations', { ...query, pageSize: 500 })
    return (answer as { hits?: ObservationHit[] }).hits ?? []
  }

  /** 像用户那样改配置文件（`config.json`）。下一次打开时生效。 */
  configure(configuration: object): void {
    writeFileSync(join(this.directory, 'Amai', 'config.json'), JSON.stringify(configuration))
  }

  /** Hub 的进程突然没了。 */
  killHub(): void {
    const node = String(this.process!.pid)
    const list = `(Get-CimInstance Win32_Process -Filter "ParentProcessId=${node} AND Name LIKE 'amai-hub%'").ProcessId`
    const [command, ...options] = process.platform === 'win32' ? ['powershell', '-NoProfile', '-Command', list] : ['pgrep', '-P', node]
    process.kill(Number(execFileSync(command, options, { encoding: 'utf8' })), 'SIGKILL')
  }

  /**
   * 哪些文件里有这段文字：Node、Hub 与它们的日志写下的一切都在一个目录里。锁文件与数据库的共享内存（预写日志的索引）里没有内容，
   * Windows 上用着时也读不了。
   */
  filesWith(text: string): string[] {
    const files = readdirSync(this.directory, { recursive: true, withFileTypes: true }).filter((entry) => entry.isFile() && !/(\.lock|-shm)$/.test(entry.name))
    return files.map((file) => join(file.parentPath, file.name)).filter((path) => readFileSync(path).includes(text))
  }

  async dispose(): Promise<void> {
    await this.quit()
    rmSync(this.directory, { recursive: true, force: true })
  }
}

interface Fixtures {
  nodeOptions: NodeOptions
  /** 另外启动一个，各有各的目录、Hub 与页面。 */
  startNode: (options: NodeOptions) => Promise<RunningNode>
  node: RunningNode
}

/** 接受其他设备与别的机器上的 Agent 时，只在回环地址上监听，不向网络开放任何东西；端口各不相同，几个测试可以同时运行。 */
async function ownNetwork(): Promise<Record<string, unknown>> {
  const server = createServer().listen(0, '127.0.0.1')
  await once(server, 'listening')
  const { port } = server.address() as AddressInfo
  await once(server.close(), 'close')
  return { hubNetworkHost: '127.0.0.1', hubNetworkPort: port }
}

export const test = base.extend<Fixtures>({
  nodeOptions: [{}, { option: true }],
  startNode: async ({ context }, use) => {
    const nodes: RunningNode[] = []
    const problems: string[] = []
    try {
      await use(async (options) => {
        const page = await context.newPage()
        page.on('pageerror', (error) => problems.push(String(error)))
        page.on('console', (message) => {
          // 没有保存画面的记录、停下的 Hub，浏览器都会报"取不到"；界面怎样说明由各个测试核对。
          if (message.type() === 'error' && !message.text().startsWith('Failed to load resource')) problems.push(message.text())
        })
        const node = new RunningNode(page, { ...options, preferences: { ...(await ownNetwork()), ...options.preferences } })
        nodes.push(node)
        await node.start()
        return node
      })
    } finally {
      await Promise.all(nodes.map((node) => node.dispose()))
    }
    expect(problems, 'errors reported by the page').toEqual([])
  },
  node: async ({ startNode, nodeOptions }, use) => use(await startNode(nodeOptions)),
})

export { expect }

export const button = (scope: Page | Locator, name: string) => scope.getByRole('button', { name, exact: true })
export const inspector = (page: Page) => page.getByRole('complementary', { name: '详情' })
export const showPage = (page: Page, name: '活动' | '记忆' | '屏幕记录') => page.getByRole('radio', { name, exact: true }).click()
export const showTab = (page: Page, name: string) => page.getByRole('tab', { name, exact: true }).click()

/** 从下拉选择里选一项。 */
export async function choose(scope: Page | Locator, name: string, option: string): Promise<void> {
  const field = scope.getByRole('combobox', { name, exact: true })
  await field.click()
  await field.page().getByRole('option', { name: option, exact: true }).click()
}
