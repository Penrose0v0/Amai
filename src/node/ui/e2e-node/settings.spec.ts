/** 设置写到真的 Hub 里：模型与向量服务、外部 Agent 的授权、保留期限；配置文件由用户手改。模型服务是这里假扮的，没有内容离开这台机器。 */
import { once } from 'node:events'
import { readFileSync } from 'node:fs'
import { createServer } from 'node:http'
import type { AddressInfo } from 'node:net'
import { join } from 'node:path'
import type { Page } from '@playwright/test'
import { button, choose, expect, showPage, showTab, test, type RunningNode } from './node'

const section = (page: Page, name: string) => page.getByRole('region', { name, exact: true })
const field = (page: Page, name: string) => page.getByRole('textbox', { name, exact: true })

const KEY = 'sk-synthetic-5d1f0c93ab27-wxyz'

/** OpenAI 兼容的模型服务：只认 `KEY`，对什么都答 OK。 */
async function startModelService() {
  const server = createServer((request, response) => {
    if (request.headers.authorization !== `Bearer ${KEY}`) return response.writeHead(401).end()
    if (request.url !== '/v1/chat/completions') return response.writeHead(404).end()
    const events = [{ choices: [{ delta: { content: 'OK' }, finish_reason: 'stop' }] }, { choices: [], usage: { prompt_tokens: 12, completion_tokens: 1 } }]
    response.writeHead(200, { 'content-type': 'text/event-stream' })
    return response.end([...events.map((event) => JSON.stringify(event)), '[DONE]'].map((data) => `data: ${data}\n\n`).join(''))
  })
  server.listen(0, '127.0.0.1')
  await once(server, 'listening')
  return { address: `http://127.0.0.1:${(server.address() as AddressInfo).port}/v1`, close: () => server.close() }
}

test('a model service is tried and used, its key is never shown, and one elsewhere is asked about first', async ({ node }) => {
  const service = await startModelService()
  try {
    const page = await node.open('settings.html')
    await showTab(page, '模型')
    const inUse = page.getByText('当前生效', { exact: true }).locator('../..')
    await choose(page, '来源', 'API Key 或模型服务（Anthropic / OpenAI 兼容）')
    await choose(page, '提供商', 'OpenAI')
    await field(page, '模型').fill('synthetic-model')
    await field(page, 'API 地址').fill(service.address)
    const key = page.locator('input[type=password]')
    await key.fill(KEY)
    await button(page, '测试连接').click()
    await expect(page.getByText('连接成功：synthetic-model，用量 12 / 1 token')).toBeVisible()
    // 测试不等于保存。
    await expect(inUse).toContainText('未选择')
    await expect(section(page, 'API Key')).not.toContainText('已保存')

    await button(section(page, 'API Key'), '保存').click()
    await expect(page.getByText('OpenAI API Key 已保存到 Amai Hub')).toBeVisible()
    await expect(section(page, 'API Key')).toContainText('wxyz')
    await expect(key).toHaveValue('')
    // 在这台机器上，不用确认。
    await button(page, '保存并应用').click()
    await expect(page.getByText('已应用：API Key · 127.0.0.1 · synthetic-model')).toBeVisible()

    await field(page, 'API 地址').fill('http://192.0.2.10/v1')
    await button(page, '保存并应用').click()
    const question = page.getByRole('alertdialog', { name: '把屏幕文字发给 192.0.2.10？' })
    await button(question, '取消').click()
    await expect(question).toBeHidden()
    await expect(inUse).toContainText('API Key · 127.0.0.1 · synthetic-model')

    await showTab(page, '助手')
    const search = section(page, '检索用的向量服务')
    await expect(search).toContainText('未配置：只按关键词检索')
    await search.getByRole('textbox', { name: '接口地址' }).fill(service.address)
    await search.getByRole('textbox', { name: '模型' }).fill('synthetic-embedding')
    await button(search, '保存').click()
    await expect(search).toContainText('已启用 · 本机 · synthetic-embedding')
    await button(search, '不使用').click()
    await expect(search).toContainText('未配置：只按关键词检索')

    // 除了 Hub 的凭据存储，密钥没有写到任何地方，页面上也没有。
    expect(await page.content()).not.toContain(KEY)
    await node.quit()
    const files = node.filesWith(KEY)
    expect(files.length).toBeGreaterThan(0)
    expect(files.filter((file) => !file.startsWith(join(node.store, 'secrets')))).toEqual([])
  } finally {
    service.close()
  }
})

test('a value in the configuration file that cannot be used is named, with what may be written there', async ({ node }) => {
  await node.quit()
  node.configure({ screen: { interval: 7 }, spool: { maxAge: 60 } })
  await node.start()
  const page = await node.open('settings.html')
  await showTab(page, '运行状态')
  const problems = section(page, '需要注意')
  await expect(problems).toContainText('配置文件里有不能用的值，已使用默认值：screen.interval, spool.maxAge')
  await expect(problems).toContainText('screen.interval 只能是 1、5、10、20、30、60 秒。')
  await expect(problems).toContainText('spool.maxAge 不能小于 600 秒。')
})

test.describe('an agent on this device', () => {
  // 只在回环地址上监听。
  test.use({ nodeOptions: { hubArguments: '--mcp-listen 127.0.0.1:0' } })

  /** 像 Agent 那样连接 Hub，返回 HTTP 状态。 */
  async function connect(node: RunningNode, token: string): Promise<number> {
    const { mcp } = JSON.parse(readFileSync(join(node.store, 'host.json'), 'utf8')) as { mcp: string }
    const clientInfo = { name: 'synthetic', version: '1' }
    const response = await fetch(mcp, {
      method: 'POST',
      headers: { authorization: `Bearer ${token}`, 'content-type': 'application/json', accept: 'application/json, text/event-stream' },
      body: JSON.stringify({ jsonrpc: '2.0', id: 1, method: 'initialize', params: { protocolVersion: '2025-06-18', capabilities: {}, clientInfo } }),
    })
    return response.status
  }

  test('is let in by a grant and shut out when it is revoked', async ({ node }) => {
    const page = await node.open('settings.html')
    await showTab(page, '隐私')
    await expect(page.getByText('还没有任何授权：外部 Agent 现在读不到任何数据。')).toBeVisible()
    await button(page, '添加授权…').click()
    const editor = page.getByRole('dialog', { name: '添加授权' })
    await editor.getByRole('textbox', { name: '名称' }).fill('example-agent')
    await button(editor, '保存').click()
    await expect(editor).toBeHidden()

    const file = join(node.store, 'mcp-tokens', 'example-agent.token')
    let token = ''
    await expect(() => (token = readFileSync(file, 'utf8').trim())).toPass()
    expect(await connect(node, token)).toBe(200)

    await page.getByRole('button', { name: /^撤销/ }).click()
    await expect(page.getByText('还没有任何授权：外部 Agent 现在读不到任何数据。')).toBeVisible()
    await expect(() => expect(node.filesWith(token)).toEqual([])).toPass()
    expect(await connect(node, token)).toBe(401)
  })
})

test.describe('what is kept', () => {
  test.use({ nodeOptions: { record: true } })

  test('is counted, and kept for a limited time only after a confirmation', async ({ node }) => {
    let page = await node.open('index.html')
    await showPage(page, '屏幕记录')
    await expect(page.locator('[data-record]').first()).toBeVisible({ timeout: 90_000 })

    page = await node.open('settings.html')
    await showTab(page, '隐私')
    await expect(section(page, '存储概况')).toContainText(/感知数据[1-9]\d* 条/)
    await expect(section(page, '定时备份')).toContainText('Hub 没有配置备份目录，无法定时备份。')

    const retention = section(page, '保留期限')
    await expect(retention.getByRole('combobox', { name: '感知文本' })).toHaveText('永久保留')
    await choose(retention, '感知文本', '只保留一段时间')
    await retention.getByRole('textbox', { name: '感知文本: 保留天数' }).fill('30')
    await button(retention, '保存').click()
    await button(page.getByRole('alertdialog', { name: '缩短感知文本的保留期限？' }), '保存并删除更早的文本').click()
    await expect(page.getByRole('alertdialog')).toBeHidden()

    await node.quit()
    await node.start()
    page = await node.open('settings.html')
    await showTab(page, '隐私')
    await expect(section(page, '保留期限').getByRole('textbox', { name: '感知文本: 保留天数' })).toHaveValue('30')
    // 都是今天的，还在。
    await expect(section(page, '存储概况')).toContainText(/感知数据[1-9]\d* 条/)
  })
})
