#!/usr/bin/env node
//
// 走一遍打好的应用的每一页，三种语言各一遍，存成图片给人看，并列出没有显示全的文字。字体与断行由系统的网页视图决定，与开发时
// 浏览器里看到的不一样，发布之前两个平台各看一次。能不能用由 verify-instance.mjs 检查，这里只看样子。
//
// 只用测试实例与合成的数据，全程暂停。
//
// 用法：tour-instance.mjs <应用> <存放图片的目录> [--languages en,ja,zh-Hans] [--probe <amai-node-probe>]
//
//   --probe   用它造出今天的屏幕记录与画面，「屏幕记录」那一页才有内容可看
//
import { cpSync, existsSync, mkdirSync } from 'node:fs'
import { join, resolve } from 'node:path'
import { parseArgs } from 'node:util'

import { Installation } from './installation.mjs'
import { InstanceClient, contract } from './instance-client.mjs'
import { sleep, step, until } from './report.mjs'
import { LIBRARY_DAY, addLibrary, addRecords } from './synthetic.mjs'

const { positionals, values: options } = parseArgs({
  allowPositionals: true, options: { languages: { type: 'string', default: 'en,ja,zh-Hans' }, probe: { type: 'string' } },
})
if (positionals.length !== 2) {
  console.error('usage: tour-instance.mjs <app> <directory for the pictures> [--languages en,ja,zh-Hans] [--probe <amai-node-probe>]')
  process.exit(2)
}
const { InterfaceLanguage, NodeService, PermissionState } = await contract('amai/node/v1/node_pb')
const { AssistantService } = await contract('amai/node/v1/assistant_pb')

const LANGUAGES = { en: InterfaceLanguage.EN, ja: InterfaceLanguage.JA, 'zh-Hans': InterfaceLanguage.ZH_HANS }
const SETTINGS = ['general', 'perception', 'model', 'assistant', 'privacy', 'devices', 'status', 'advanced']

const [path, pictures] = positionals.map((path) => resolve(path))
const installed = new Installation(path)
if (!installed.isTest || existsSync(installed.data)) {
  console.error(installed.isTest ? `✗ ${installed.data} already exists` : `✗ ${path} is not a test instance`)
  process.exit(2)
}
installed.forgetPreferences()
addLibrary(installed)
if (options.probe) addRecords(installed, resolve(options.probe), { tag: 'T', base: Math.floor(Date.now() / 1000) - 600, images: 1 }, 24)
const app = new InstanceClient(installed.data)
const node = app.client(NodeService)
const assistant = app.client(AssistantService)
try {
  for (const language of options.languages.split(',')) {
    step(language)
    mkdirSync(join(pictures, language), { recursive: true })
    await tour(language)
  }
} finally {
  if (installed.running('Amai').length > 0) await quit()
  installed.erase()
}
console.log(`the pictures are in ${pictures}`)

/** 每种语言都重新启动一次：从外面改的语言，已经有的页面不知道。 */
async function tour(language) {
  installed.launch('--background')
  const { permissions } = await app.connected()
  await node.setRecording({ recording: false })
  await node.updatePreferences({ interfaceLanguage: LANGUAGES[language] })

  await app.close('onboarding')
  await until(async () => !(await find('onboarding')))
  await node.reopenOnboarding({})
  const needsPermission = permissions.some(({ state }) => state !== PermissionState.NOT_REQUIRED)
  const steps = ['welcome', 'privacy', ...(needsPermission ? ['permission'] : []), 'memory-model', 'assistant', 'done']
  // 上一种语言走到过最后一步，页面记着：先退回第一步。最左边的按钮是「上一步」，第一步没有它。
  await settled('onboarding', language)
  while (await pressed('onboarding', 'footer > div > button')) await sleep(100)
  for (const [index, name] of steps.entries()) {
    // 右边那一组的第一个按钮是「下一步」，选模型那一步是「稍后设置」。最后的「开始记录」不按。
    if (index > 0) await app.press('onboarding', 'footer > div > div:last-child > button:first-child')
    await keep('onboarding', language, `onboarding-${index + 1}-${name}`)
  }
  await node.finishOnboarding({})

  await until(async () => (await node.getStatus({})).status.outbox?.pending === 0n)
  await assistant.openSource({ source: { category: 'daily', date: LIBRARY_DAY } })
  await keep('main', language, 'main-1-activity')
  for (const category of ['work', 'social']) {
    await assistant.openSource({ source: { category } })
    await keep('main', language, `main-2-memories-${category}`)
  }
  await app.press('main', 'header [role=radio]:nth-of-type(3)')
  await keep('main', language, 'main-3-screen')

  await app.open('settings')
  for (const [index, name] of SETTINGS.entries()) {
    await until(() => pressed('settings', `[role=tab]:nth-of-type(${index + 1})`))
    await keep('settings', language, `settings-${index + 1}-${name}`)
  }

  // 没有固定的面板一失去焦点就收起。
  await assistant.setPanelOptions({ pinned: true })
  await app.open('assistant')
  await keep('assistant', language, 'assistant')
  await quit()
}

async function quit() {
  await app.quit()
  if (!(await until(() => installed.running().length === 0, 40_000))) throw new Error('the app does not quit')
}

/** 有这一处可点时点一下，返回有没有。 */
function pressed(page, what) {
  return app.press(page, what).then(() => true, () => false)
}

async function find(page, pictures = false) {
  return (await app.look({ pictures })).windows.find((window) => window.page === page)
}

/** 等页面用上这种语言，内容不再变。 */
async function settled(page, language) {
  let last
  const isSettled = await until(async () => {
    const before = last
    last = (await find(page))?.content
    return last?.language === language && last.text > 0 && last.text === before?.text
  })
  if (!isSettled) throw new Error(`the ${page} page is not ready in ${language}: ${JSON.stringify(last)}`)
}

/** 存下页面现在的样子。 */
async function keep(page, language, name) {
  await settled(page, language)
  // 切换时的动画。
  await sleep(300)
  const { picture, cut } = await find(page, true)
  if (picture) cpSync(picture, join(pictures, language, `${name}.png`))
  console.log(`    ${name}${picture ? '' : ': no picture'}`)
  for (const text of cut ?? []) console.log(`      ✂ ${text.replaceAll('\n', ' ⏎ ')}`)
}
