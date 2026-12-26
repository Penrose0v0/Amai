/**
 * 设置的「设备」页、加入另一台设备上的 Hub 的对话框、配对确认窗口里要有真的排版、焦点与键盘才看得出来的部分；其余在旁边的组件测试里。
 *
 * 两个窗口的大小都是固定的，测试就用那个大小。
 */
import type { Locator, Page, TestInfo } from '@playwright/test'
import { HubPhase } from '../src/gen/amai/node/v1/node_pb'
import { expect, expectNoHorizontalOverflow, test, type Parameters } from './app'

const SETTINGS = { width: 620, height: 560 }
const PAIRING = { width: 380, height: 270 }

/** 每种语言、深浅色与平台都覆盖到，不逐一组合。 */
const LOOKS: Parameters[] = [
  { lang: 'zh-Hans', theme: 'light', platform: 'macos' },
  { lang: 'zh-Hans', theme: 'dark', platform: 'windows' },
  { lang: 'en', theme: 'light', platform: 'windows' },
  { lang: 'en', theme: 'dark', platform: 'macos' },
  { lang: 'ja', theme: 'light', platform: 'windows' },
  { lang: 'ja', theme: 'dark', platform: 'macos' },
]
const nameOf = (parameters: Parameters) => Object.values(parameters).join('-')

/** 标签的位置与语言无关。 */
const DEVICES_TAB = 5
/** 模拟的 Hub 给出的验证码，见 src/mock/services/hub.ts。 */
const CODE = 'K7QM-3XPD'
const LONG_NAME = 'Demo Hub on a Mac with a rather long name in the study'
const LONG_ADDRESS = '[2001:db8:85a3::8a2e:370:7334]:47800'

/** 页面里 `amaiMock` 用到的部分，见 src/mock/world.ts。 */
interface Mock {
  report: (status: object) => void
  adjust: (method: { parent: { typeName: string }; name: string }, change: (reply: { requests: { deviceName: string }[] }) => void) => void
}

const panel = (page: Page) => page.getByRole('tabpanel')
const region = (page: Page, index: number) => panel(page).getByRole('region').nth(index)
const dialog = (page: Page) => page.getByRole('dialog').or(page.getByRole('alertdialog'))

/** WebKit 与 macOS 的其他应用一样，缺省时 Tab 只停在输入框上；按住 Option 才经过每一个控件。 */
const tabKey = (page: Page) => (page.context().browser()?.browserType().name() === 'webkit' ? 'Alt+Tab' : 'Tab')

/** 按 Tab 直到焦点落在要找的控件上，中间有几个不管。 */
async function tabTo(page: Page, target: Locator) {
  for (let presses = 0; presses < 40; presses += 1) {
    if (await target.evaluate((element) => element === document.activeElement)) return
    await page.keyboard.press(tabKey(page))
  }
  throw new Error(`Tab never reached ${target.toString()}`)
}

async function showDevices(page: Page) {
  await page.getByRole('tab').nth(DEVICES_TAB).click()
  await expect(panel(page).getByRole('region').first()).toBeVisible()
}

/** 留一张截图，没有内容被挤出去。长的一页从上到下每一屏一张。 */
function looker(page: Page, info: TestInfo) {
  const shoot = (name: string) => page.screenshot({ path: info.outputPath(`${name}.png`), animations: 'disabled' })
  return async (name: string, scrolling?: Locator) => {
    await expectNoHorizontalOverflow(page)
    if (!scrolling) return shoot(name)
    const [height, visible] = await scrolling.evaluate(({ scrollHeight, clientHeight }) => [scrollHeight, clientHeight] as const)
    for (let top = 0, screen = 1; screen === 1 || top + 40 < height; top += visible - 40, screen += 1) {
      await scrolling.evaluate((element, to) => element.scrollTo(0, to), top)
      await shoot(`${name}-${screen}`)
    }
    await scrolling.evaluate((element) => element.scrollTo(0, 0))
  }
}

test.describe('the devices page', () => {
  test.use({ viewport: SETTINGS })
  const scrolling = (page: Page) => panel(page).locator('.overflow-y-auto').first()

  for (const parameters of LOOKS) {
    test(`fits its window with the own hub: ${nameOf(parameters)}`, async ({ open }, info) => {
      const page = await open('settings.html', parameters)
      const look = looker(page, info)
      await showDevices(page)
      await panel(page).getByRole('switch').click()
      await expect(region(page, 0).getByRole('listitem').first()).toBeVisible()
      await look('own', scrolling(page))

      await region(page, 1).getByRole('button').click()
      await expect(dialog(page)).toBeVisible()
      await look('remove')
      await page.keyboard.press('Escape')
      await expect(dialog(page)).toHaveCount(0)
    })

    test(`fits its window with another hub: ${nameOf(parameters)}`, async ({ open }, info) => {
      const page = await open('settings.html', { ...parameters, remote: '1' })
      const look = looker(page, info)
      const report = (phase: HubPhase) =>
        page.evaluate(([hubPhase, name, address]) => (window as unknown as { amaiMock: Mock }).amaiMock.report({ hub: { phase: hubPhase, remote: true, name, address, hubVersion: '0.4.0' } }), [
          phase,
          LONG_NAME,
          LONG_ADDRESS,
        ] as const)
      await showDevices(page)
      await expect(region(page, 2)).toBeVisible()
      await look('other', scrolling(page))

      for (const phase of [HubPhase.UNREACHABLE, HubPhase.IDENTITY_CHANGED]) {
        await report(phase)
        await expect(region(page, 0).getByText(LONG_ADDRESS)).toBeVisible()
        await look(HubPhase[phase].toLowerCase())
      }
      // 按钮依次是：重新配对、更改地址、断开。
      const buttons = region(page, 0).getByRole('button')
      await buttons.nth(1).click()
      await expect(region(page, 0).getByRole('textbox')).toBeFocused()
      await region(page, 0).getByRole('textbox').fill('impostor.with-a-rather-long-host-name.example.com:47800')
      await page.keyboard.press('Enter')
      await expect(region(page, 0).getByRole('alert')).toBeVisible()
      await look('address')
      await buttons.last().click()
      await expect(dialog(page)).toBeVisible()
      await look('disconnect')
      await page.keyboard.press('Escape')
      await buttons.first().click()
      await expect(dialog(page).getByRole('textbox')).toBeFocused()
      await look('pair')
      await page.keyboard.press('Escape')
      await region(page, 2).getByRole('button').first().click()
      await expect(dialog(page)).toBeVisible()
      await look('discard')
    })
  }
})

test.describe('with the keyboard alone', () => {
  test.use({ viewport: SETTINGS })
  const button = (page: Page, name: string) => page.getByRole('button', { name, exact: true })

  test('the own hub is opened to other devices, and a device is removed', async ({ open }) => {
    const page = await open('settings.html', { platform: 'macos' })
    await showDevices(page)
    await tabTo(page, page.getByRole('switch', { name: '允许其他设备连接' }))
    await page.keyboard.press('Space')
    await expect(page.getByText('192.0.2.10:7419')).toBeVisible()
    await tabTo(page, page.getByRole('combobox', { name: '网络' }))
    await page.keyboard.press('Enter')
    await expect(page.getByRole('option', { name: '所有网络' })).toBeFocused()
    await page.keyboard.press('ArrowDown')
    await expect(page.getByRole('option', { name: '192.0.2.10' })).toBeFocused()
    await page.keyboard.press('Enter')
    await expect(page.getByText('demo-mac.local:7419')).toHaveCount(0)
    await expect(page.getByRole('combobox', { name: '网络' })).toBeFocused()

    // 不能撤销的操作：焦点先在"取消"上。
    await tabTo(page, button(page, '移除…'))
    await page.keyboard.press('Enter')
    await expect(button(page, '取消')).toBeFocused()
    await page.keyboard.press('Escape')
    await expect(button(page, '移除…')).toBeFocused()
    await page.keyboard.press('Enter')
    await tabTo(page, button(page, '移除'))
    await page.keyboard.press('Enter')
    await expect(page.getByRole('alertdialog')).toHaveCount(0)
    await expect(page.getByText('Demo Laptop')).toHaveCount(0)
  })

  test('another hub is joined from the dialog, left again and reconnected', async ({ open }) => {
    const page = await open('settings.html', { platform: 'macos' })
    await showDevices(page)
    const connect = button(page, '连接…')
    await tabTo(page, connect)
    await page.keyboard.press('Enter')
    const join = page.getByRole('dialog', { name: '连接到另一台 Mac 上的 Amai' })
    await expect(join.getByRole('textbox', { name: '地址' })).toBeFocused()
    await page.keyboard.press('Escape')
    await expect(join).toHaveCount(0)
    await expect(connect).toBeFocused()

    await page.keyboard.press('Enter')
    await page.keyboard.type('192.0.2.10')
    await page.keyboard.press('Enter')
    await expect(join.getByRole('textbox', { name: '验证码' })).toBeFocused()
    await page.keyboard.type(CODE)
    await page.keyboard.press('Enter')
    await expect(button(page, '重新启动 Amai')).toBeFocused()
    await page.keyboard.press('Enter')
    await expect(join).toHaveCount(0)

    // 换了地址：改完之后焦点还在原来的地方。
    await expect(page.getByRole('region', { name: '「Demo Hub」上的 Amai' })).toBeVisible()
    await tabTo(page, button(page, '更改…'))
    await page.keyboard.press('Enter')
    await expect(page.getByRole('textbox', { name: '地址' })).toBeFocused()
    await page.keyboard.press('ControlOrMeta+a')
    await page.keyboard.type('unreachable.local')
    await page.keyboard.press('Enter')
    await expect(page.getByRole('alert')).toBeVisible()
    await page.keyboard.press('Escape')
    await expect(button(page, '更改…')).toBeFocused()

    await tabTo(page, button(page, '断开…'))
    await page.keyboard.press('Enter')
    await tabTo(page, button(page, '重新启动 Amai'))
    await page.keyboard.press('Enter')
    await tabTo(page, button(page, '重新连接…'))
    await page.keyboard.press('Enter')
    await expect(page.getByRole('alertdialog', { name: '重新连接到「Demo Hub」？' })).toBeVisible()
  })
})

test.describe('the join dialog', () => {
  test.use({ viewport: SETTINGS })

  for (const parameters of LOOKS) {
    test(`fits the settings window: ${nameOf(parameters)}`, async ({ open }, info) => {
      const page = await open('settings.html', parameters)
      await showDevices(page)
      // 没有允许其他设备连接时，这一页的第一个按钮是「连接…」。
      await panel(page).getByRole('button').first().click()
      const join = dialog(page)
      const field = join.getByRole('textbox')
      const buttons = join.getByRole('button')
      const take = looker(page, info)
      const look = async (step: string) => {
        // 不管说明多长，按钮总在窗口里。
        expect(await buttons.count()).toBeGreaterThan(0)
        for (const button of await buttons.all()) await expect(button).toBeInViewport({ ratio: 1 })
        await take(step)
      }
      await expect(field).toBeFocused()
      await look('1-address')
      await page.keyboard.type('unreachable.local')
      await page.keyboard.press('Enter')
      await expect(page.getByRole('status')).toBeVisible()
      await look('2-connecting')
      // 原因很长，有的语言里要滚动：出现时已经滚动到看得见整段的地方。
      await expect(page.getByRole('alert')).toBeInViewport({ ratio: 0.99 })
      await expect(field).toBeFocused()
      await expect(field).toBeInViewport({ ratio: 0.99 })
      await look('3-unreachable')

      await field.fill('192.168.1.5')
      await page.keyboard.press('Enter')
      await expect(page.getByText('Demo Hub')).toBeVisible()
      await look('4-waiting')
      await expect(field).toBeFocused()
      await look('5-code')
      await page.keyboard.type('ABCD-EFGH')
      await page.keyboard.press('Enter')
      await expect(page.getByRole('status')).toBeVisible()
      await look('6-checking')
      await expect(page.getByRole('alert')).toBeVisible()
      await look('7-wrong')
      await page.keyboard.type(CODE)
      await page.keyboard.press('Enter')
      await expect(field).toHaveCount(0)
      await expect(buttons).toHaveCount(1)
      await expect(buttons).toBeFocused()
      await look('8-done')
    })
  }
})

test.describe('the pairing window', () => {
  test.use({ viewport: PAIRING })

  /** 名称是对方自己填的：从下一次打开起，请求连接的设备有一个很长的名称。 */
  const useLongName = (page: Page) =>
    page.addInitScript(() => {
      let mock: Mock
      Object.defineProperty(globalThis, 'amaiMock', {
        get: () => mock,
        set: (value: Mock) => {
          mock = value
          mock.adjust({ parent: { typeName: 'amai.v1.PairingService' }, name: 'ListPairingRequests' }, ({ requests }) => {
            for (const request of requests) request.deviceName = 'ThinkPad X1 Carbon Generation 12 of Somebody With A Very Long Name (Living Room)'
          })
        },
      })
    })

  for (const parameters of LOOKS) {
    test(`fits its window: ${nameOf(parameters)}`, async ({ open }, info) => {
      const page = await open('pairing.html', parameters)
      const buttons = page.getByRole('button')
      const take = looker(page, info)
      const look = async (step: string) => {
        const [height, visible] = await page.getByRole('status').evaluate(({ scrollHeight, clientHeight }) => [scrollHeight, clientHeight] as const)
        expect(height, 'everything is visible without scrolling').toBeLessThanOrEqual(visible)
        for (const button of await buttons.all()) await expect(button).toBeInViewport({ ratio: 1 })
        await take(step)
      }
      const answer = async (name: string) => {
        await expect(buttons).toHaveCount(2)
        await look(`${name}-asking`)
        // 「允许」写在后面：左右的位置由系统决定，次序不变。
        await buttons.last().click()
        await expect(page.getByText(CODE)).toBeVisible()
        await look(`${name}-code`)
      }
      await answer('short')
      await useLongName(page)
      await open('pairing.html', parameters)
      await answer('long')
      // 模拟的新设备过几秒输入验证码。
      await expect(buttons).toHaveCount(1, { timeout: 10_000 })
      await look('long-connected')
    })
  }
})
