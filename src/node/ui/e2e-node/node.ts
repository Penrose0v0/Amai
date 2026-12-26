/** 启动一个真的 Node（`amai-node-probe serve`），它自己启动并监管一个真的 Hub。每个测试一份，结束时都停下。 */
import { execFileSync, spawn, type ChildProcess } from 'node:child_process'
import { once } from 'node:events'
import { mkdtempSync, rmSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join, resolve } from 'node:path'
import { createInterface } from 'node:readline'
import { expect, test as base, type Page } from '@playwright/test'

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
}

export class RunningNode {
  private process: ChildProcess | undefined
  private address = ''
  private token = ''
  readonly directory = mkdtempSync(join(tmpdir(), 'amai-ui-node-'))

  constructor(
    private readonly page: Page,
    private readonly options: NodeOptions,
  ) {}

  async start(): Promise<void> {
    const switches = this.options.record ? ['--record'] : []
    this.process = spawn(program('AMAI_NODE_PROBE'), ['serve', '--dir', this.directory, '--hub-bin', program('AMAI_HUB_BIN'), '--assets', PAGES, ...switches], {
      env: { ...process.env, AMAI_HUB_TEST_ASSISTANT_MODEL: 'scripted' },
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
    process.kill('SIGTERM')
    await once(process, 'exit')
  }

  /** 从系统的菜单里那样打开一个窗口。 */
  async open(entry: string): Promise<Page> {
    await this.page.goto('about:blank')
    await this.page.goto(`${this.address}/${entry}#token=${this.token}`)
    return this.page
  }

  /** 按快捷键唤出助手面板：先读好正在看的窗口与选中的文字，再显示。 */
  async summonAssistant(): Promise<Page> {
    const response = await fetch(`${this.address}/panel/open`, { method: 'POST', headers: { authorization: `Bearer ${this.token}` } })
    expect(response.status).toBe(204)
    return this.open('assistant.html')
  }

  /** Hub 的进程突然没了。 */
  killHub(): void {
    const hub = execFileSync('pgrep', ['-P', String(this.process!.pid)], { encoding: 'utf8' }).trim()
    process.kill(Number(hub), 'SIGKILL')
  }

  /** 另一台设备上的 Node：没有界面，记录的内容由它的名字与序号决定（src/node/probe/src/synthetic.rs）。 */
  otherDevice(name: string) {
    const directory = join(this.directory, `device-${name}`)
    const run = (args: string[], input?: string) =>
      execFileSync(program('AMAI_NODE_PROBE'), [args[0]!, '--dir', directory, ...args.slice(1)], { encoding: 'utf8', input, stdio: ['pipe', 'pipe', 'ignore'] })
    return {
      pair: (invitation: { code: string; fingerprint: string; address: string }) =>
        run(['pair', '--name', name], JSON.stringify({ pairing_code: invitation.code, fingerprint: invitation.fingerprint, addresses: [invitation.address] })),
      record: (batches: number) => run(['run', '--tag', name, '--base', String(Math.floor(Date.now() / 1000) - 3600), '--through', String(batches), '--timeout', '30']),
    }
  }

  async dispose(): Promise<void> {
    await this.quit()
    rmSync(this.directory, { recursive: true, force: true })
  }
}

interface Fixtures {
  nodeOptions: NodeOptions
  node: RunningNode
}

export const test = base.extend<Fixtures>({
  nodeOptions: [{}, { option: true }],
  node: async ({ page, nodeOptions }, use) => {
    const problems: string[] = []
    page.on('pageerror', (error) => problems.push(String(error)))
    page.on('console', (message) => {
      // 没有保存画面的记录、停下的 Hub，浏览器都会报"取不到"；界面怎样说明由各个测试核对。
      if (message.type() === 'error' && !message.text().startsWith('Failed to load resource')) problems.push(message.text())
    })
    const node = new RunningNode(page, nodeOptions)
    try {
      await node.start()
      await use(node)
    } finally {
      await node.dispose()
    }
    expect(problems, 'errors reported by the page').toEqual([])
  },
})

export { expect }
