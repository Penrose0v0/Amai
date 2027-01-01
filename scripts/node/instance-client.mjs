//
// 从外面使用一个测试实例里正在运行的应用（src/node/app/src/verify.rs）：页面能做的调用都能做，还能看它有哪些窗口、打开窗口、
// 请它退出。各个验证脚本共用（例如还可以有两台设备之间的）：
//
//   const app = new InstanceClient('/…/Amai-Test-x')     // 要在应用启动之前
//   const { NodeService } = await contract('amai/node/v1/node_pb')
//   await app.client(NodeService).getStatus({})
//
// 契约的代码与 Connect 的包用界面（src/node/ui）那一份，先在那里 `npm ci`。需要 Node.js 22.15 以上（registerHooks）。
//
import { mkdirSync, readFileSync, renameSync, rmSync, writeFileSync } from 'node:fs'
import { registerHooks, stripTypeScriptTypes } from 'node:module'
import { dirname, join } from 'node:path'
import { fileURLToPath, pathToFileURL } from 'node:url'

import { sleep } from './report.mjs'

const root = join(dirname(fileURLToPath(import.meta.url)), '../..')
const ui = join(root, 'src/node/ui')
const generated = pathToFileURL(join(ui, 'src/gen')).href

registerHooks({
  resolve(specifier, context, next) {
    // 生成的代码互相引用时不写扩展名；包都装在界面那里。
    if (specifier.startsWith('.') && context.parentURL?.startsWith(generated)) return next(`${specifier}.ts`, context)
    if (/^@(connectrpc|bufbuild)\//.test(specifier)) return next(specifier, { ...context, parentURL: pathToFileURL(join(ui, 'package.json')).href })
    return next(specifier, context)
  },
  load(url, context, next) {
    if (!url.startsWith(generated)) return next(url, context)
    const source = stripTypeScriptTypes(readFileSync(fileURLToPath(url), 'utf8'), { mode: 'transform' })
    return { format: 'module', source, shortCircuit: true }
  },
})

const { createClient } = await import('@connectrpc/connect')
const { createConnectTransport } = await import('@connectrpc/connect-web')

/** 一个契约文件生成的代码，例如 `amai/node/v1/node_pb`。 */
export const contract = (name) => import(`${generated}/${name}.ts`)

export class InstanceClient {
  #directory
  #next = 1
  #queue = Promise.resolve()
  #transport = createConnectTransport({ baseUrl: 'http://amai', useBinaryFormat: true, fetch: (input, init) => this.#fetch(input, init) })

  /** `data` 是测试实例的数据目录。应用启动时看到 `verify` 目录才会回答，所以要先准备好。 */
  constructor(data) {
    this.#directory = join(data, 'verify')
    rmSync(this.#directory, { recursive: true, force: true })
    mkdirSync(this.#directory, { recursive: true })
  }

  client(service) {
    return createClient(service, this.#transport)
  }

  /** 应用请用户选文件夹时，选中的是这一个（由脚本建立；没有时算取消）。 */
  get folder() {
    return join(this.#directory, 'folder')
  }

  /** 等它启动，与 Hub 连上，返回那时的状态。 */
  async connected(limit = 120_000) {
    const { HubPhase, NodeService } = await contract('amai/node/v1/node_pb')
    let phase
    for (const deadline = Date.now() + limit; Date.now() < deadline; await sleep(200)) {
      const { status } = await this.client(NodeService).getStatus({})
      phase = status.hub?.phase
      if (phase === HubPhase.CONNECTED) return status
    }
    throw new Error(`the Hub is not connected after ${limit / 1000} s (${HubPhase[phase]})`)
  }

  /** 走完引导，停在暂停。先暂停再完成：还没有选择过时，完成引导会开始记录。 */
  async setUpPaused() {
    const { NodeService } = await contract('amai/node/v1/node_pb')
    const { onboardingRequired } = await this.connected()
    const node = this.client(NodeService)
    await node.setRecording({ recording: false })
    if (onboardingRequired) await node.finishOnboarding({})
  }

  /**
   * 现在有哪些窗口、页面起来没有。`pictures` 时还有 `picture`（图片的路径）与 `cut`（没有显示全的文字）。
   * `own` 是系统的窗口清单里自己的窗口：一共几个，其中几个照排除规则不会被采集。
   */
  async look({ pictures = false } = {}) {
    const seen = await this.ask({ look: { pictures } })
    for (const window of seen.windows) if (window.picture) window.picture = join(this.#directory, window.picture)
    return seen
  }

  open(page) {
    return this.ask({ open: page })
  }

  close(page) {
    return this.ask({ close: page })
  }

  /** 点一下页面里的一处（CSS 选择器）。 */
  press(page, what) {
    return this.ask({ press: { page, what } })
  }

  quit() {
    return this.ask({ quit: null })
  }

  /** 一次一件：等前一件答完再送下一件。 */
  ask(action, limit = 60_000) {
    const answer = this.#queue.then(() => this.#exchange(action, limit))
    this.#queue = answer.catch(() => {})
    return answer
  }

  async #exchange(action, limit) {
    const id = this.#next++
    const request = join(this.#directory, 'request.json')
    const reply = join(this.#directory, 'reply.json')
    writeFileSync(`${request}.new`, JSON.stringify({ id, ...action }))
    renameSync(`${request}.new`, request)
    for (const deadline = Date.now() + limit; Date.now() < deadline; await sleep(50)) {
      let text
      try {
        text = readFileSync(reply, 'utf8')
      } catch {
        continue
      }
      rmSync(reply, { force: true })
      const answer = JSON.parse(text)
      // 上一次没有等到的回答。
      if (answer.id !== id) continue
      if (answer.error !== undefined) throw new Error(answer.error)
      return answer.result
    }
    rmSync(request, { force: true })
    throw new Error(`the app did not answer within ${limit / 1000} s`)
  }

  async #fetch(input, init) {
    const { pathname: path } = new URL(input)
    const body = Buffer.from(await new Response(init.body).arrayBuffer()).toString('base64')
    const { status, headers, body: answer } = await this.ask({ call: { path, headers: Object.fromEntries(new Headers(init.headers)), body } })
    return new Response(Buffer.from(answer, 'base64'), { status, headers })
  }
}
