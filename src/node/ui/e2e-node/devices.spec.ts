/** 两台设备，各是一个完整的 Node：一台的 Hub 接受另一台，屏幕记录都存到一处（ADR-0026、ADR-0027）。 */
import { once } from 'node:events'
import { createServer, type AddressInfo } from 'node:net'
import type { Page } from '@playwright/test'
import { button, expect, showPage, showTab, test, type NodeOptions, type RunningNode } from './node'

const LAPTOP = '出门带的笔记本'
const NOTE = '出门之前写下的一句'
const note = (page: Page) => page.getByRole('main', { name: '活动' }).getByRole('button', { name: NOTE })
const records = (page: Page) => page.locator('[data-record]')
/** 笔记本的设备页上，它正在用的另一台设备上的 Hub。 */
const remote = (page: Page) => page.getByRole('region', { name: /^「.+」上的 Amai$/ })

/** 接受其他设备的一台。只在回环地址上监听，不向网络开放任何东西；端口各不相同，几个测试可以同时运行。 */
async function homeOptions(): Promise<NodeOptions> {
  const server = createServer().listen(0, '127.0.0.1')
  await once(server, 'listening')
  const { port } = server.address() as AddressInfo
  await once(server.close(), 'close')
  return { preferences: { hubNetworkHost: '127.0.0.1', hubNetworkPort: port } }
}

async function openDevices(node: RunningNode): Promise<Page> {
  const page = await node.open('settings.html')
  await showTab(page, '设备')
  return page
}

async function openMain(node: RunningNode, page: '活动' | '屏幕记录'): Promise<Page> {
  const window = await node.open('index.html')
  await showPage(window, page)
  return window
}

/** 允许其他设备连接，返回在它们上面要输入的地址。 */
async function acceptDevices(home: RunningNode): Promise<string> {
  const page = await openDevices(home)
  await page.getByRole('switch', { name: '允许其他设备连接' }).click()
  return (await page.getByText(/^127\.0\.0\.1:\d+$/).textContent())!
}

/** 在已经打开的对话框里配对，直到笔记本开始重新启动。`address` 已经填好时只核对它。 */
async function pair(onLaptop: Page, home: RunningNode, address: string, isFilledIn = false): Promise<void> {
  const join = onLaptop.getByRole('dialog')
  const field = join.getByRole('textbox', { name: '地址' })
  if (isFilledIn) await expect(field).toHaveValue(address)
  else await field.fill(address)
  await onLaptop.keyboard.press('Enter')
  // Hub 用这台机器自己的名称。
  await expect(join).toContainText('允许之后，那边会显示一个验证码')

  const atHome = await home.open('pairing.html')
  await expect(atHome.getByRole('heading')).toContainText(LAPTOP)
  await button(atHome, '允许').click()
  const code = (await atHome.getByText(/^[A-Z0-9]{4}-[A-Z0-9]{4}$/).textContent())!
  await join.getByRole('textbox', { name: '验证码' }).fill(code)
  await onLaptop.keyboard.press('Enter')
  await expect(join.getByRole('status')).toContainText(/^已与「.+」配对$/)
  await expect(atHome.getByRole('heading')).toContainText('已连接')
  await Promise.all([onLaptop.waitForResponse(/Relaunch/), button(join, '重新启动 Amai').click()])
}

/** 笔记本重新启动之后，等它连上这个地址上的 Hub。 */
async function connected(laptop: RunningNode, address: string): Promise<Page> {
  let page!: Page
  await expect(async () => {
    page = await openDevices(laptop)
    await expect(remote(page)).toContainText(address, { timeout: 2000 })
    await expect(remote(page)).toContainText('已连接', { timeout: 2000 })
  }).toPass({ timeout: 30_000 })
  return page
}

async function removeLaptop(home: RunningNode): Promise<void> {
  const page = await openDevices(home)
  await expect(page.getByText(LAPTOP, { exact: true })).toBeVisible()
  await button(page, '移除…').click()
  await page.getByRole('alertdialog').getByRole('button', { name: '移除' }).click()
  await expect(page.getByText(LAPTOP, { exact: true })).toBeHidden()
}

test('another device joins, its records arrive, and it can be removed', async ({ startNode }) => {
  const home = await startNode(await homeOptions())
  const laptop = await startNode({ name: LAPTOP, record: true })
  const address = await acceptDevices(home)

  let onLaptop = await openDevices(laptop)
  await button(onLaptop, '连接…').click()
  await pair(onLaptop, home, address)

  // 笔记本上看到的是另一台的 Hub，刚刚在它屏幕上的内容也存在那里。
  onLaptop = await connected(laptop, address)
  await expect(records(await openMain(home, '屏幕记录')).first()).toBeVisible({ timeout: 90_000 })

  await removeLaptop(home)
  // 上传先发现不再被接受，界面随即跟上。
  await expect(remote(onLaptop)).toContainText('重新配对', { timeout: 10_000 })

  // 主窗口说的是真正的原因，不是"会自动恢复"；从那里直接到能重新配对的那一页。
  await showTab(onLaptop, '通用')
  const main = await laptop.open('index.html')
  const notice = main.getByRole('alert')
  await expect(notice).toContainText('不再接受这台')
  await Promise.all([main.waitForResponse(/OpenSettings/), button(notice, '打开设备设置…').click()])
  onLaptop = await laptop.open('settings.html')
  await expect(onLaptop.getByRole('tab', { selected: true })).toHaveText('设备')
  await expect(button(remote(onLaptop), '开始…')).toBeVisible()
})

test('a device finds the other hub at its new address, goes back to its own, and pairs again', async ({ startNode }) => {
  const home = await startNode(await homeOptions())
  const laptop = await startNode({ name: LAPTOP, record: true })
  const address = await acceptDevices(home)
  // 改用另一台的之前，自己的 Hub 里已经有内容。
  let onLaptop = await openMain(laptop, '活动')
  await onLaptop.getByLabel('新建笔记').click()
  const editor = onLaptop.getByRole('dialog')
  await editor.getByRole('textbox').first().fill(NOTE)
  await button(editor, '保存').click()
  await expect(note(onLaptop)).toBeVisible()

  onLaptop = await openDevices(laptop)
  await button(onLaptop, '连接…').click()
  await pair(onLaptop, home, address)
  onLaptop = await connected(laptop, address)

  // 连不上的地址不保存。证书相同的就是同一个 Hub，不用重新配对。
  const moved = address.replace('127.0.0.1', 'localhost')
  await button(remote(onLaptop), '更改…').click()
  const field = remote(onLaptop).getByRole('textbox', { name: '地址' })
  await field.fill('127.0.0.1:9')
  await field.press('Enter')
  await expect(remote(onLaptop)).toContainText('连不上这个地址')
  await field.fill(moved)
  await Promise.all([onLaptop.waitForResponse(/ChangeHubAddress/), field.press('Enter')])
  await connected(laptop, moved)

  // 自己的记忆留在原处，没有合并过去；两边随时可以换回来。
  const relaunch = async (page: Page) => {
    const confirm = page.getByRole('alertdialog').getByRole('button', { name: '重新启动 Amai' })
    await Promise.all([page.waitForResponse(/SwitchHub/), confirm.click()])
  }
  onLaptop = await openMain(laptop, '活动')
  await expect(onLaptop.getByLabel('新建笔记')).toBeEnabled()
  await expect(note(onLaptop)).toBeHidden()
  onLaptop = await openDevices(laptop)
  await button(remote(onLaptop), '断开…').click()
  await relaunch(onLaptop)
  await expect(note(await openMain(laptop, '活动'))).toBeVisible({ timeout: 30_000 })
  onLaptop = await openDevices(laptop)
  await button(onLaptop, '重新连接…').click()
  await relaunch(onLaptop)
  onLaptop = await connected(laptop, moved)

  // 被移除之后照常记录；再配对一次，留下的记录由用户决定要不要上传。
  await removeLaptop(home)
  await expect(remote(onLaptop)).toContainText('重新配对', { timeout: 10_000 })
  await showTab(onLaptop, '运行状态')
  await expect(onLaptop.getByRole('region', { name: 'Amai Hub' })).toContainText(/\d 条 · /, { timeout: 30_000 })
  await showTab(onLaptop, '设备')
  await button(remote(onLaptop), '开始…').click()
  await pair(onLaptop, home, moved, true)
  onLaptop = await connected(laptop, moved)
  const left = (page: Page) => page.getByRole('region', { name: '还没上传的记录' })
  await expect(left(onLaptop)).toContainText('上一次配对时留下的')
  await button(left(onLaptop), '恢复').click()
  await expect(left(onLaptop)).toContainText(/已恢复 \d+ 条，正在上传。/)
  await expect(left(await openDevices(laptop))).toBeHidden()
})
