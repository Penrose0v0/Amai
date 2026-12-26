/** 两台设备，各是一个完整的 Node：一台的 Hub 接受另一台，屏幕记录都存到一处（ADR-0026、ADR-0027）。 */
import { button, expect, showPage, showTab, test } from './node'

test('another device joins, its records arrive, and it can be removed', async ({ startNode }) => {
  // 只在回环地址上监听：测试不向网络开放任何东西。
  const home = await startNode({ preferences: { hubNetworkHost: '127.0.0.1' } })
  const laptop = await startNode({ name: '出门带的笔记本', record: true })

  let atHome = await home.open('settings.html')
  await showTab(atHome, '设备')
  await atHome.getByRole('switch', { name: '允许其他设备连接' }).click()
  const address = (await atHome.getByText(/^127\.0\.0\.1:\d+$/).textContent())!

  let onLaptop = await laptop.open('settings.html')
  await showTab(onLaptop, '设备')
  await button(onLaptop, '连接…').click()
  const join = onLaptop.getByRole('dialog')
  await join.getByRole('textbox', { name: '地址' }).fill(address)
  await onLaptop.keyboard.press('Enter')
  // Hub 用这台机器自己的名称。
  await expect(join).toContainText('允许之后，那边会显示一个验证码')

  atHome = await home.open('pairing.html')
  await expect(atHome.getByRole('heading')).toContainText('出门带的笔记本')
  await button(atHome, '允许').click()
  const code = (await atHome.getByText(/^[A-Z0-9]{4}-[A-Z0-9]{4}$/).textContent())!
  await join.getByRole('textbox', { name: '验证码' }).fill(code)
  await onLaptop.keyboard.press('Enter')
  await expect(join.getByRole('status')).toContainText(/^已与「.+」配对$/)
  await expect(atHome.getByRole('heading')).toContainText('已连接')
  await Promise.all([onLaptop.waitForResponse(/Relaunch/), button(join, '重新启动 Amai').click()])

  // 笔记本上看到的是另一台的 Hub，刚刚在它屏幕上的内容也存在那里。
  const remote = () => onLaptop.getByRole('region', { name: /^「.+」上的 Amai$/ })
  await expect(async () => {
    onLaptop = await laptop.open('settings.html')
    await showTab(onLaptop, '设备')
    await expect(remote()).toContainText('已连接', { timeout: 2000 })
  }).toPass({ timeout: 30_000 })
  atHome = await home.open('index.html')
  await showPage(atHome, '屏幕记录')
  await expect(atHome.locator('[data-record]').first()).toBeVisible({ timeout: 90_000 })

  atHome = await home.open('settings.html')
  await showTab(atHome, '设备')
  await expect(atHome.getByText('出门带的笔记本', { exact: true })).toBeVisible()
  await button(atHome, '移除…').click()
  await atHome.getByRole('alertdialog').getByRole('button', { name: '移除' }).click()
  await expect(atHome.getByText('出门带的笔记本', { exact: true })).toBeHidden()
  // 上传先发现不再被接受，界面随即跟上。
  await expect(remote()).toContainText('重新配对', { timeout: 10_000 })
})
