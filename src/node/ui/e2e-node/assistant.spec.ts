/** 助手面板、真的 Node 与真的 Amai Agent（agent.ts）。回答由模拟的执行层给出，不调用任何模型。 */
import type { Page } from '@playwright/test'
import { isAgentAvailable, startAgent, type RunningAgent } from './agent'
import { button, choose, expect, showTab, test as base, type RunningNode } from './node'

const test = base.extend<{ agent: RunningAgent }>({
  // eslint-disable-next-line no-empty-pattern -- Playwright 要求写成解构
  agent: async ({}, use) => {
    const agent = await startAgent()
    await use(agent)
    await agent.stop()
  },
})

const answers = (page: Page) => page.getByRole('log')
const lastAnswer = (page: Page) => answers(page).locator('> :last-child')
const input = (page: Page) => page.getByRole('textbox')

/** 上一轮结束之后问一个问题，等它开始回答。 */
async function ask(page: Page, question: string) {
  await expect(button(page, '停止')).toBeHidden({ timeout: 30_000 })
  await input(page).fill(question)
  await input(page).press('Enter')
  await expect(input(page)).toHaveValue('')
  await expect(lastAnswer(page)).toContainText(question)
}

/** 问一个问题，等到回答是 `answer`，而且已经说完。 */
async function expectAnswer(page: Page, question: string, answer: string | RegExp) {
  await ask(page, question)
  await expect(button(page, '停止')).toBeHidden({ timeout: 30_000 })
  await expect(lastAnswer(page)).toContainText(answer)
}

/** 在设置里连接那台机器上的 Agent。 */
async function pair(node: RunningNode, agent: RunningAgent): Promise<Page> {
  const page = await node.open('settings.html')
  await showTab(page, '助手')
  await button(page, '连接…').click()
  const dialog = page.getByRole('dialog')
  await dialog.getByRole('textbox', { name: '地址' }).fill(agent.address)
  await button(page, '下一步').click()
  const code = dialog.getByRole('textbox', { name: '验证码' })
  await code.fill('0000-0000')
  await button(page, '配对').click()
  await expect(dialog).toContainText('验证码不对，还可以再试 2 次。')
  await code.fill(await agent.code())
  await button(page, '配对').click()
  await expect(dialog).toBeHidden()
  await expect(page.getByRole('region', { name: 'Amai Agent' }).getByText('已连接')).toBeVisible()
  return page
}

// 终端排在第四个：照缺省的节奏要将近两分钟才轮到。
test.use({ nodeOptions: { record: true, pace: 1500 } })

test('without an agent the panel says so and leads to the settings', async ({ node }) => {
  const page = await node.summonAssistant()
  await expect(page.getByText('先设置 Amai Agent')).toBeVisible()
  await expect(button(page, '打开设置…')).toBeVisible()
})

test.describe('with an agent on another machine', () => {
  test.skip(!isAgentAvailable, 'AMAI_AGENT_BIN, AMAI_AGENT_MOCK and AMAI_AGENT_RUNTIME are not set')

  test('a question carries what is on the screen, without the credentials on it', async ({ node, agent }) => {
    test.setTimeout(240_000)
    await pair(node, agent)
    // 合成的桌面轮到终端、并且写出假凭据那一行时再打开面板。
    const visible = /正在看 Terminal · .+ · 已选中文字/
    let page = await node.summonAssistant()
    await expect(async () => {
      page = await node.summonAssistant()
      await expect(page.getByText(visible)).toBeVisible({ timeout: 1000 })
      // 写着假凭据的那一行整行换成了一句说明。
      await expectAnswer(page, 'SEEN withheld by Amai', 'yes')
    }).toPass({ timeout: 180_000 })
    await expectAnswer(page, 'SEEN sk-ant-', 'no')
    await expectAnswer(page, 'SEEN Active app: Terminal', 'yes')
    // 一直露着一角的密码管理器。
    await expectAnswer(page, 'SEEN NEVER-CAPTURED', 'no')
    await button(page, '带上屏幕').click()
    await expectAnswer(page, 'LOOK', /sees image\/(jpeg|heic) of \d{4,} bytes/)

    await input(page).fill('我的密码是 hunter2')
    await input(page).press('Enter')
    await expect(input(page)).toHaveValue('我的密码是 hunter2')
    await expect(answers(page)).not.toContainText('hunter2')
  })

  test('answers can be stopped, and conversations outlive the app', async ({ node, agent }) => {
    await pair(node, agent)
    let page = await node.summonAssistant()
    await expectAnswer(page, '第一个问题', 'echo: 第一个问题')
    await ask(page, 'SLEEP')
    await expect(page.getByText('正在思考…')).toBeVisible()
    await button(page, '停止').click()
    await expect(lastAnswer(page)).toContainText('已停止。')
    await button(page, '重新生成').click()
    await expect(button(page, '停止')).toBeVisible()
    await button(page, '停止').click()
    await expect(lastAnswer(page)).toContainText('已停止。')

    // 重新启动之后自己连上，对话还在历史里，接着用。
    await node.quit()
    await node.start()
    page = await node.summonAssistant()
    await button(page, '查看历史对话').click()
    const history = page.getByRole('dialog', { name: '对话历史' })
    await history.getByRole('button', { name: /第一个问题/ }).first().click()
    await expect(answers(page)).toContainText('echo: 第一个问题')
    await expectAnswer(page, 'SEEN 第一个问题', 'yes')

    await button(page, '查看历史对话').click()
    await history.getByRole('button', { name: /^删除「第一个问题/ }).click()
    await page.getByRole('alertdialog').getByRole('button', { name: '删除' }).click()
    // 正在看的就是这一个：面板回到空白的对话。
    await expect(answers(page)).toBeHidden()
    await button(page, '查看历史对话').click()
    await expect(page.getByText('还没有对话')).toBeVisible()
  })

  test('nothing runs before the user allows it', async ({ node, agent }) => {
    await pair(node, agent)
    const page = await node.summonAssistant()
    await ask(page, 'RUN touch report.txt')
    await expect(page.getByRole('group', { name: '操作的全部内容' })).toContainText('touch report.txt')
    await button(page, '拒绝').click()
    await expect(lastAnswer(page)).toContainText('run refused')
    await ask(page, 'RUN touch report.txt')
    await button(page, '允许一次').click()
    await expect(lastAnswer(page)).toContainText('run allowed')
    // 只允许过一次：再问。
    await ask(page, 'RUN touch report.txt')
    await button(page, '拒绝').click()
    await expect(lastAnswer(page)).toContainText('run refused')
  })

  test('the agent reads the memory it was given, and operates the device it was allowed to', async ({ node, agent }) => {
    await node.call('amai.v1.NoteService/CreateNote', { scope: { category: 'general' }, body: 'The harbour office opens at nine.', privacyLevel: 'PRIVACY_LEVEL_L1' })
    const memory = 'CALL amai/get_memory {"category": "general"}'
    let page = await pair(node, agent)
    const access = page.getByRole('region', { name: '个人记忆' })
    await choose(access, '综合', 'L1 中')
    await button(page, '保存并应用').click()
    await page.getByRole('alertdialog').getByRole('button', { name: '允许' }).click()
    await expect(access.getByText(/已连接，可以使用 \d+ 个工具/)).toBeVisible({ timeout: 30_000 })
    page = await node.summonAssistant()
    await expectAnswer(page, memory, 'The harbour office opens at nine.')

    page = await node.open('settings.html')
    await showTab(page, '助手')
    await page.getByRole('switch', { name: /^允许操作这台/ }).click()
    const name = (await node.call('amai.v1.PairingService/ListDevices', {})) as { devices: { name: string; isCaller?: boolean }[] }
    const device = name.devices.find(({ isCaller }) => isCaller)!.name
    await choose(page.getByRole('region', { name: device, exact: true }), '运行命令', '先问我')
    page = await node.summonAssistant()
    await ask(page, `CALL amai/run_command ${JSON.stringify({ device, command: 'echo from-here' })}`)
    await expect(page.getByRole('group', { name: '操作的全部内容' })).toContainText('echo from-here')
    // 任意命令只能逐次批准。
    await expect(page.getByRole('button', { name: /^(允许|拒绝)/ })).toHaveCount(2)
    await button(page, '允许一次').click()
    await expect(button(page, '停止')).toBeHidden({ timeout: 30_000 })
    // 批准之后真的交到了这台设备上；这里的设备什么也不执行（验证工具用的是 control::inert）。
    await expect(lastAnswer(page)).toContainText('The command could not be started.')
  })
})
