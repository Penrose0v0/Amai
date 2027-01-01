/**
 * 设置里「助手」一页要有真的排版、焦点与键盘才看得出来的部分；其余在它旁边的组件测试里。
 *
 * 设置窗口的大小是固定的，测试就用那个大小。
 */
import type { Page, TestInfo } from '@playwright/test'
import { AgentProblemKind, MemoryLinkStatus } from '../src/gen/amai/node/v1/agent_pb'
import { expect, expectNoHorizontalOverflow, mockAgent, tabTo, test, type Parameters } from './app'

test.use({ viewport: { width: 620, height: 560 } })

/** 每种语言、深浅色、平台、Hub 在哪里都覆盖到，不逐一组合。Windows 上只能用另一台机器上的 Agent。 */
const LOOKS: Parameters[] = [
  { lang: 'zh-Hans', theme: 'light', platform: 'macos' },
  { lang: 'zh-Hans', theme: 'dark', platform: 'windows', remote: '1' },
  { lang: 'en', theme: 'light', platform: 'windows' },
  { lang: 'en', theme: 'dark', platform: 'macos', remote: '1' },
  { lang: 'ja', theme: 'light', platform: 'windows', remote: '1' },
  { lang: 'ja', theme: 'dark', platform: 'macos' },
]
const nameOf = ({ lang, theme, platform, remote }: Parameters) => [lang, theme, platform, ...(remote ? ['remote'] : [])].join('-')

// 标签、各节与各节里的控件的位置与语言无关
const ASSISTANT_TAB = 3
const SECTIONS = { agent: 0, backend: 1, memory: 2, control: 3 }

const panel = (page: Page) => page.getByRole('tabpanel')
const section = (page: Page, index: number) => panel(page).getByRole('region').nth(index)
const alert = (page: Page) => page.getByRole('alertdialog')
const button = (page: Page, name: string) => page.getByRole('button', { name, exact: true })

async function openPage(open: (entry: string, parameters?: Parameters) => Promise<Page>, parameters: Parameters): Promise<Page> {
  const page = await open('settings.html', parameters)
  await page.getByRole('tab').nth(ASSISTANT_TAB).click()
  await expect(section(page, SECTIONS.control)).toBeVisible()
  return page
}

function looker(page: Page, info: TestInfo) {
  const shoot = async (name: string) => {
    await expectNoHorizontalOverflow(page)
    await page.screenshot({ path: info.outputPath(`${name}.png`), animations: 'disabled' })
  }
  /** 从上到下每一屏一张。 */
  const scroll = async (name: string) => {
    const scrolling = panel(page).locator('.overflow-y-auto').first()
    const [height, visible] = await scrolling.evaluate(({ scrollHeight, clientHeight }) => [scrollHeight, clientHeight] as const)
    for (let top = 0, screen = 1; screen === 1 || top + 40 < height; top += visible - 40, screen += 1) {
      await scrolling.evaluate((element, to) => element.scrollTo(0, to), top)
      await shoot(`${name}-${screen}`)
    }
    await scrolling.evaluate((element) => element.scrollTo(0, 0))
  }
  return { shoot, scroll }
}

for (const parameters of LOOKS) {
  test(`the assistant page fits its window: ${nameOf(parameters)}`, async ({ open }, info) => {
    const page = await openPage(open, parameters)
    const { shoot, scroll } = looker(page, info)
    const agent = await mockAgent(page)
    await expect(section(page, SECTIONS.memory).getByRole('combobox')).toHaveCount(8)
    await section(page, SECTIONS.memory).getByRole('button', { expanded: false }).last().click()
    await scroll('connected')

    // 同时开放两个 L2 的主题：确认的说明最长的时候。
    for (const topic of [4, 5]) {
      await section(page, SECTIONS.memory).getByRole('combobox').nth(topic).click()
      await page.getByRole('option').last().click()
      await expect(page.getByRole('listbox')).toHaveCount(0)
    }
    await agent.evaluate((agent, status) => agent.linkMemory({ status, opensNetwork: true }), MemoryLinkStatus.OWN)
    await section(page, SECTIONS.memory).locator('button[type="submit"]').click()
    await expect(alert(page)).toBeInViewport({ ratio: 1 })
    await shoot('consent')
    await page.keyboard.press('Escape')
    await expect(alert(page)).toHaveCount(0)

    // 做事之前：全部直接允许
    await section(page, SECTIONS.backend).getByRole('combobox').nth(1).click()
    await page.getByRole('option').nth(3).click()
    await expect(alert(page)).toBeInViewport({ ratio: 1 })
    await shoot('allow-all')
    await page.keyboard.press('Escape')
    await expect(alert(page)).toHaveCount(0)

    await section(page, SECTIONS.agent).getByRole('button').last().click()
    await expect(alert(page)).toBeInViewport({ ratio: 1 })
    await shoot('remove')
    await page.keyboard.press('Escape')
    await expect(alert(page)).toHaveCount(0)
  })

  test(`the assistant page fits when something is wrong or under way: ${nameOf(parameters)}`, async ({ open }, info) => {
    const page = await openPage(open, { ...parameters, agent: 'offline' })
    const { shoot, scroll } = looker(page, info)
    const agent = await mockAgent(page)
    await shoot('offline')
    await agent.evaluate(
      (agent, [failed, reason]) => {
        agent.become(agent.state.value.canInstall ? 'local' : 'remote')
        agent.linkMemory({ status: failed, error: 'Post "https://a-rather-long-host-name.example.com:7419/mcp": dial tcp 192.0.2.10:7419: connect: connection refused' })
        agent.set({
          problem: { kind: reason },
          reachableAddresses: ['192.0.2.10:7718', '198.51.100.7:7718', 'a-rather-long-host-name.example.com:7718'],
          settings: { ...agent.state.value.settings, openToNetwork: true, permissions: 'approve-reads+a-rule-the-user-wrote' },
          backendSetup: { backend: 'claude', pageUrl: 'https://example.com/login', pageCode: 'WXYZ-1234', asksForCode: true },
        })
      },
      [MemoryLinkStatus.FAILED, AgentProblemKind.UNREACHABLE] as const,
    )
    await expect(panel(page).getByRole('link')).toBeVisible()
    await scroll('trouble')
    await agent.evaluate((agent) => agent.become('unpaired'))
    await expect(panel(page).getByRole('link')).toHaveCount(0)
    await shoot('unpaired')
    await agent.evaluate((agent) => agent.become('none'))
    await expect(section(page, 1).getByRole('switch')).toBeVisible()
    await shoot('none')

    // 对话框也在窗口里：最长的说明是连不上的时候。
    await section(page, SECTIONS.agent).getByRole('button').last().click()
    const dialog = page.getByRole('dialog')
    await dialog.getByRole('textbox').fill('unreachable')
    await page.keyboard.press('Enter')
    await expect(dialog.getByRole('alert')).toBeInViewport({ ratio: 1 })
    await expect(dialog).toBeInViewport({ ratio: 1 })
    await shoot('unreachable')
    await dialog.getByRole('textbox').fill('192.0.2.20')
    await page.keyboard.press('Enter')
    await expect(dialog.locator('code')).toBeVisible()
    await dialog.getByRole('textbox').fill('AAAA-AAAA')
    await page.keyboard.press('Enter')
    await expect(dialog.getByRole('alert')).toBeInViewport({ ratio: 1 })
    await shoot('wrong-code')
  })
}

test('an agent on another machine is paired and given access with the keyboard alone', async ({ open }) => {
  const page = await openPage(open, { platform: 'macos', agent: 'none' })
  await tabTo(page, button(page, '连接…'))
  await page.keyboard.press('Enter')
  const dialog = page.getByRole('dialog')
  await expect(dialog.getByRole('textbox', { name: '地址' })).toBeFocused()
  await page.keyboard.press('Escape')
  await expect(dialog).toHaveCount(0)
  await expect(button(page, '连接…')).toBeFocused()
  await page.keyboard.press('Enter')
  await expect(dialog.getByRole('textbox', { name: '地址' })).toBeFocused()
  await page.keyboard.type('192.0.2.20')
  await page.keyboard.press('Enter')
  await expect(dialog.getByRole('textbox', { name: '验证码' })).toBeFocused()
  await page.keyboard.type('K7QM-3XPD')
  await page.keyboard.press('Enter')
  await expect(dialog).toHaveCount(0)

  const health = page.getByRole('combobox', { name: '健康' })
  await tabTo(page, health)
  await page.keyboard.press('Enter')
  await expect(page.getByRole('option', { name: '禁止访问' })).toBeFocused()
  await page.keyboard.press('End')
  await expect(page.getByRole('option').last()).toBeFocused()
  await page.keyboard.press('Enter')
  await expect(health).toBeFocused()
  await tabTo(page, button(page, '保存并应用'))
  await page.keyboard.press('Enter')
  await expect(alert(page)).toContainText('「健康」开放到了 L2')
  await expect(alert(page)).toContainText('这台 Mac 会开始接受来自网络的连接')
  await expect(button(page, '取消')).toBeFocused()
  await tabTo(page, button(page, '允许'))
  await page.keyboard.press('Enter')
  await expect(alert(page)).toHaveCount(0)
  await expect(page.getByText('已连接，可以使用 6 个工具')).toBeVisible()
  await expect(button(page, '保存并应用')).toBeDisabled()
})
