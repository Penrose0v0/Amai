/** 排除规则写在配置文件里，改后重新打开应用才生效。合成的桌面见 src/node/probe/src/desktop.rs。 */
import { expect, test, type ObservationQuery, type RunningNode } from './node'

test.use({ nodeOptions: { record: true, pace: 1000 } })

/** 等到有这样的记录。刚打开时 Hub 还没有就绪。 */
const appears = (node: RunningNode, query: ObservationQuery) =>
  expect(async () => expect(await node.search(query)).not.toEqual([])).toPass({ timeout: 90_000 })

test('an app and a window excluded in the configuration leave nothing behind from the next start on', async ({ node }) => {
  // 排除之前：两份内容都记了下来。
  await appears(node, { keywords: '网站的首页', windowTitle: '周会纪要' })
  await appears(node, { keywords: 'high tide', windowTitle: 'tide_table.py' })

  await node.quit()
  node.configure({
    exclusions: { bundleIds: ['com.1password.1password', '1Password.exe', 'com.microsoft.VSCode', 'Code.exe'], windowRules: [{ titleContains: '周会' }] },
  })
  const fromTime = new Date().toISOString()
  await node.start()

  // 终端在编辑器之后才到最前面：有了它的内容，说明前面的应用都轮到过了。
  await appears(node, { fromTime, keywords: 'Harumi', windowTitle: 'zsh' })
  const records = await node.search({ fromTime })
  // 被排除的应用连名字都不出现；只排除了一个窗口的应用照常记录，除了那个窗口的标题与文字。
  expect(records.filter((record) => record.appName === 'Code')).toEqual([])
  expect(records.filter((record) => record.windowTitle?.includes('周会') || (record.appName === 'Notes' && !record.windowTitle && record.excerpt))).toEqual([])
  for (const query of [{ keywords: '网站的首页', windowTitle: '周会' }, { keywords: 'high tide' }, { keywords: 'LookupError' }, { keywords: 'NEVER-CAPTURED' }]) {
    expect(await node.search({ fromTime, ...query }), query.keywords).toEqual([])
  }
})
