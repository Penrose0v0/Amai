import { Code, ConnectError } from '@connectrpc/connect'
import { screen, waitFor, within } from '@testing-library/react'
import { describe, expect, test } from 'vitest'
import { DeviceService } from '@/gen/amai/node/v1/devices_pb'
import { PrivacyLevel } from '@/gen/amai/v1/common_pb'
import { PrivacyService } from '@/gen/amai/v1/privacy_pb'
import { ModelSource, SettingsService } from '@/gen/amai/v1/settings_pb'
import { call } from '@/lib/rpc'
import { renderWithMock } from '@/test/render'
import { choose, fill, section } from '../shared/testing'
import PrivacyPage from './privacy'

const CODE = 'claude-code · 外部 Agentexternal:claude-code'
const DESKTOP = 'claude-desktop · MCP 客户端external:mcp:claude-desktop'
const NOTES = 'notes-sync · 外部 Agentexternal:notes-sync'

const unavailable = new ConnectError('busy', Code.Unavailable)
const grantsOf = async (principal: string) => (await call(PrivacyService.method.listGrants, {})).grants.filter((grant) => grant.principal === principal)
const settings = async () => (await call(SettingsService.method.getSettings, {})).settings!
const button = (name: string, container?: HTMLElement) => (container ? within(container) : screen).getByRole('button', { name })
const editor = () => screen.findByRole('dialog', { name: /^(添加|修改)授权$/ })

async function openPrivacy(params?: Record<string, string>) {
  const rendered = await renderWithMock(<PrivacyPage />, params)
  await screen.findByRole('region', { name: '外部 Agent 的访问授权' })
  return rendered
}

describe('who can read what', () => {
  test('the assistant is one of the agents; other records are shown but not changed here', async () => {
    await openPrivacy()
    const assistant = section('Amai Agent · 助手external:mcp:amai-agent')
    expect(assistant).toHaveTextContent('没有开放的类别：社交、健康和财务。')
    expect(within(assistant).getByRole('button', { name: '修改: 活动记录' })).toBeEnabled()
    expect(section('外部 Agent 的访问授权')).toHaveTextContent('助手由 Amai Agent 执行，用同一套规则；它的授权在「助手」设置里也能修改。')
    // 以前的内置助手留下的授权不再起作用，不列出来。
    expect(await grantsOf('assistant')).not.toHaveLength(0)
    expect(section('其他记录')).not.toHaveTextContent('assistant')
    expect(section('其他记录')).toHaveTextContent('engine:chatgpt:example-large · Amai 的记忆生成上限 L3 极高')
    expect(within(section('其他记录')).queryByRole('button')).toBeNull()
    expect(section(DESKTOP)).toHaveTextContent('没有开放任何记忆类别')
    expect(section(DESKTOP)).toHaveTextContent('感知数据上限 L1 中 · 允许图像')
  })

  test('says so when nobody has access', async () => {
    const { user } = await openPrivacy({ scale: 'empty', agent: 'none' })
    expect(section('外部 Agent 的访问授权')).toHaveTextContent('还没有任何授权：外部 Agent 现在读不到任何数据。')
    expect(screen.queryByRole('region', { name: '其他记录' })).toBeNull()
    await user.click(button('添加授权…'))
    await fill(user, '名称', 'claude-desktop')
    await user.click(button('保存'))
    // 只开放了选的那一个范围，上限是缺省的 L1，不含图像。
    expect(await screen.findByRole('region', { name: DESKTOP })).toHaveTextContent('感知数据上限 L1 中 · 不含图像')
    expect(await grantsOf('external:mcp:claude-desktop')).toMatchObject([{ scope: 'observation', maxLevel: PrivacyLevel.L1, sensitiveConfirmed: false, allowsImages: false }])
    expect(screen.queryByText(/还没有任何授权/)).toBeNull()
    expect(button('添加授权…')).toHaveFocus()
  })

  test('grants that cannot be read are not shown as "nobody has access"', async () => {
    const { user, world } = await renderWithMock(<PrivacyPage />, { scale: 'empty', agent: 'none' })
    world.fail(PrivacyService.method.listGrants, new ConnectError('disk', Code.Internal))
    expect(await screen.findByText('无法读取授权：出错了，请重试。')).toBeVisible()
    expect(screen.queryByText(/还没有任何授权/)).toBeNull()
    expect(screen.queryByRole('button', { name: '添加授权…' })).toBeNull()
    world.recover(PrivacyService.method.listGrants)
    await user.click(within(section('外部 Agent 的访问授权')).getByRole('button', { name: '重试' }))
    expect(await screen.findByText(/还没有任何授权/)).toBeVisible()
  })
})

describe('changing the access of an agent', () => {
  test('adding a scope to an agent starts with one it lacks', async () => {
    const { user } = await openPrivacy()
    await user.click(button('为这个 Agent 添加范围…', section(CODE)))
    const dialog = await editor()
    expect(within(dialog).getByText('external:claude-code')).toBeVisible()
    expect(within(dialog).getByRole('combobox', { name: '范围' })).toHaveTextContent('感知数据')
    await user.click(within(dialog).getByRole('switch', { name: '允许读取图像' }))
    await user.click(button('保存', dialog))
    await waitFor(async () => expect((await grantsOf('external:claude-code')).map(({ scope }) => scope)).toEqual(['activity', 'memory:general', 'memory:work', 'observation']))
    expect((await grantsOf('external:claude-code')).at(-1)).toMatchObject({ allowsImages: true })
  })

  test('a name with spaces or an existing grant is refused before anything is written', async () => {
    const { user } = await openPrivacy()
    await user.click(button('添加授权…'))
    const dialog = await editor()
    await user.click(button('保存', dialog))
    expect(await within(dialog).findByRole('alert')).toHaveTextContent('请填写 Agent 的名称，名称里不能有空格。')
    await fill(user, '名称', 'claude-desktop')
    // 草稿一变，之前的错误就作废。
    expect(within(dialog).queryByRole('alert')).toBeNull()
    await user.click(button('保存', dialog))
    expect(await within(dialog).findByRole('alert')).toHaveTextContent('这个 Agent 在这个范围已经有授权了，请直接修改那一条。')
    await user.click(button('取消', dialog))
    expect(screen.queryByRole('dialog')).toBeNull()
    expect(await grantsOf('external:mcp:claude-desktop')).toHaveLength(2)
  })

  test('L2 is opened only after a separate confirmation', async () => {
    const { user } = await openPrivacy()
    await user.click(button('修改: 活动记录', section(CODE)))
    const dialog = await editor()
    expect(within(dialog).queryByRole('textbox')).toBeNull()
    await choose(user, '等级上限', 'L2 高')
    await user.click(button('保存', dialog))

    const question = await screen.findByRole('alertdialog', { name: '允许这个外部 Agent 读取 L2 高敏感内容？' })
    expect(question).toHaveTextContent('external:claude-code 将能读取「活动记录」里标为 L2 的内容')
    await user.click(button('取消', question))
    expect((await grantsOf('external:claude-code'))[0]).toMatchObject({ scope: 'activity', maxLevel: PrivacyLevel.L1 })

    // 草稿还在，可以再来一次。
    await user.click(button('保存', await editor()))
    await user.click(await screen.findByRole('button', { name: '允许读取 L2' }))
    await waitFor(() => expect(section(CODE)).toHaveTextContent('活动记录上限 L2 高 · 已确认开放 L2'))
    expect(screen.queryByRole('dialog')).toBeNull()
    expect((await grantsOf('external:claude-code'))[0]).toMatchObject({ scope: 'activity', maxLevel: PrivacyLevel.L2, sensitiveConfirmed: true })
  })

  test('lowering a confirmed L2 forgets the confirmation', async () => {
    const { user } = await openPrivacy()
    await user.click(button('修改: 记忆 · 工作', section(NOTES)))
    // 这个主题的例子就在旁边，选等级时用得上。
    expect(await editor()).toHaveTextContent('这个主题的等级示例')
    await choose(user, '等级上限', 'L1 中')
    await user.click(button('保存', await editor()))
    await waitFor(() => expect(section(NOTES)).toHaveTextContent('记忆 · 工作上限 L1 中'))
    expect((await grantsOf('external:notes-sync'))[0]).toMatchObject({ maxLevel: PrivacyLevel.L1, sensitiveConfirmed: false })

    await user.click(button('修改: 记忆 · 工作', section(NOTES)))
    await choose(user, '等级上限', 'L2 高')
    await user.click(button('保存', await editor()))
    expect(await screen.findByRole('alertdialog')).toBeVisible()
  })

  test('a grant that was not saved keeps the draft and says why', async () => {
    const { user, world } = await openPrivacy()
    world.fail(PrivacyService.method.setGrant, unavailable)
    await user.click(button('添加授权…'))
    const dialog = await editor()
    await choose(user, '类型', '其他外部 Agent')
    await fill(user, '名称', 'example-agent')
    await user.click(button('保存', dialog))
    expect(await within(dialog).findByRole('alert')).toHaveTextContent('Amai Hub 现在处理不了，请稍后再试。')
    expect(within(dialog).getByText('external:example-agent')).toBeVisible()
    world.recover(PrivacyService.method.setGrant)
    await user.click(button('保存', dialog))
    expect(await screen.findByRole('region', { name: 'example-agent · 外部 Agentexternal:example-agent' })).toBeVisible()
  })

  test('an agent on another device is pointed out after adding it, and only then', async () => {
    const { user, world } = await openPrivacy()
    const notice = /「laptop-client」是另一台设备上的 Agent，这项授权对它生效/
    const add = async (scope: string) => {
      await user.click(button('添加授权…'))
      await fill(user, '名称', 'laptop-client')
      await choose(user, '范围', scope)
      await user.click(button('保存', await editor()))
      await waitFor(() => expect(section('laptop-client · MCP 客户端external:mcp:laptop-client')).toHaveTextContent(scope))
    }
    // 查不出来不影响授权，也不当成失败。
    world.fail(DeviceService.method.locateAgent, unavailable)
    await add('活动记录')
    expect(screen.queryByText(notice)).toBeNull()
    expect(screen.queryByRole('alert')).toBeNull()

    world.recover(DeviceService.method.locateAgent)
    await add('感知数据')
    expect(await screen.findByText(notice)).toBeVisible()
    await user.click(button('修改: 感知数据', section('laptop-client · MCP 客户端external:mcp:laptop-client')))
    await user.click(button('保存', await editor()))
    await waitFor(() => expect(screen.queryByText(notice)).toBeNull())
  })

  test('revoking takes effect at once and leaves the keyboard somewhere useful', async () => {
    const { user } = await openPrivacy()
    button('撤销: 记忆 · 工作', section(CODE)).focus()
    await user.keyboard('{Enter}')
    await waitFor(() => expect(section(CODE)).not.toHaveTextContent('记忆 · 工作'))
    expect((await grantsOf('external:claude-code')).map(({ scope }) => scope)).toEqual(['activity', 'memory:general'])
    expect(button('添加授权…')).toHaveFocus()

    await user.click(button('撤销: 记忆 · 工作', section(NOTES)))
    await waitFor(() => expect(screen.queryByRole('region', { name: NOTES })).toBeNull())
  })

  test('a failed revocation keeps the grant and is explained next to it', async () => {
    const { user, world } = await openPrivacy()
    world.fail(PrivacyService.method.removeGrant, unavailable)
    await user.click(button('撤销: 活动记录', section(DESKTOP)))
    expect(await within(section(DESKTOP)).findByRole('alert')).toHaveTextContent('没有撤销：Amai Hub 现在处理不了，请稍后再试。')
    expect(within(section(CODE)).queryByRole('alert')).toBeNull()
    expect(await grantsOf('external:mcp:claude-desktop')).toHaveLength(2)
  })
})

describe('the memory engine', () => {
  test('names the engine and changes whether it may see images', async () => {
    const { user } = await openPrivacy()
    expect(section('Amai 的记忆生成')).toHaveTextContent('当前引擎云端模型 · OpenAI（ChatGPT）')
    const images = screen.getByRole('switch', { name: '允许把图像发给云端引擎' })
    expect(images).not.toBeChecked()
    await user.click(images)
    await waitFor(() => expect(images).toBeEnabled())
    expect(images).toBeChecked()
    expect((await settings()).cloudEngineImages).toBe(true)
  })

  test('an unsaved change goes back and is explained', async () => {
    const { user, world } = await openPrivacy()
    world.fail(SettingsService.method.updateSettings, unavailable)
    const images = screen.getByRole('switch', { name: '允许把图像发给云端引擎' })
    await user.click(images)
    expect(await screen.findByText('这项设置没有保存：Amai Hub 现在处理不了，请稍后再试。')).toBeVisible()
    expect(images).not.toBeChecked()
  })

  test('a model on this machine, and no model at all', async () => {
    const { world, client } = await openPrivacy()
    world.adjust(SettingsService.method.getSettings, (reply) => {
      reply.memoryEngine!.cloud = false
    })
    await client.invalidateQueries()
    await waitFor(() => expect(section('Amai 的记忆生成')).toHaveTextContent('当前引擎本机模型'))
    world.adjust(SettingsService.method.getSettings, (reply) => {
      reply.settings!.memoryModel!.source = ModelSource.UNSPECIFIED
    })
    await client.invalidateQueries()
    await waitFor(() => expect(section('Amai 的记忆生成')).toHaveTextContent('当前引擎还没有选择记忆模型'))
  })
})

describe('how long observations are kept', () => {
  const days = (name: string) => screen.getByRole('textbox', { name: `${name}: 保留天数` })

  test('limiting text that was kept forever deletes, so it asks first', async () => {
    const { user } = await openPrivacy()
    const retention = section('保留期限')
    expect(screen.getByRole('combobox', { name: '感知文本' })).toHaveTextContent('永久保留')
    expect(within(retention).queryByRole('button', { name: '保存' })).toBeNull()

    await choose(user, '感知文本', '只保留一段时间')
    expect(days('感知文本')).toHaveValue('90')
    await user.click(button('还原', retention))
    expect(screen.getByRole('combobox', { name: '感知文本' })).toHaveTextContent('永久保留')

    await choose(user, '感知文本', '只保留一段时间')
    await user.clear(days('感知文本'))
    await user.type(days('感知文本'), '30{Enter}')
    const question = await screen.findByRole('alertdialog', { name: '缩短感知文本的保留期限？' })
    expect(question).toHaveTextContent('早于 30 天的感知文本会被自动删除')
    await user.click(button('取消', question))
    expect((await settings()).textRetentionDays).toBeUndefined()
    expect(days('感知文本')).toHaveValue('30')

    await user.click(button('保存', retention))
    await user.click(await screen.findByRole('button', { name: '保存并删除更早的文本' }))
    await waitFor(() => expect(within(retention).queryByRole('button', { name: '保存' })).toBeNull())
    expect(await settings()).toMatchObject({ textRetentionDays: 30, imageRetentionDays: 10 })
    expect(days('感知文本')).toHaveValue('30')
  })

  test('images have their own period; keeping them longer asks nothing', async () => {
    const { user } = await openPrivacy()
    expect(days('图像')).toHaveValue('10')
    await user.clear(days('图像'))
    await user.type(days('图像'), '45{Enter}')
    await waitFor(async () => expect((await settings()).imageRetentionDays).toBe(45))
    expect(screen.queryByRole('alertdialog')).toBeNull()

    await user.clear(days('图像'))
    await user.type(days('图像'), '5{Enter}')
    expect(await screen.findByRole('alertdialog', { name: '缩短图像的保留期限？' })).toHaveTextContent('早于 5 天的屏幕画面会被自动删除')
    await user.click(button('保存并删除更早的图像'))
    await waitFor(async () => expect((await settings()).imageRetentionDays).toBe(5))

    await choose(user, '图像', '永久保留')
    await user.click(button('保存', section('保留期限')))
    await waitFor(async () => expect((await settings()).imageRetentionDays).toBeUndefined())
    expect((await settings()).textRetentionDays).toBeUndefined()
  })

  test('a number of days that makes no sense cannot be saved', async () => {
    const { user } = await openPrivacy()
    const retention = section('保留期限')
    for (const text of ['', '0', '3651', '200000']) {
      await user.clear(days('图像'))
      if (text) await user.type(days('图像'), text)
      expect(within(retention).getByRole('alert')).toHaveTextContent('保留天数要在 1 到 3,650 之间。')
      expect(button('保存', retention)).toBeDisabled()
    }
    await user.clear(days('图像'))
    await user.type(days('图像'), '1 000')
    expect(days('图像')).toHaveValue('1000')
    expect(within(retention).queryByRole('alert')).toBeNull()
  })

  test('a period that was not saved stays as typed and is explained', async () => {
    const { user, world } = await openPrivacy()
    world.fail(SettingsService.method.updateSettings, unavailable)
    await user.clear(days('图像'))
    await user.type(days('图像'), '60{Enter}')
    expect(await within(section('保留期限')).findByRole('alert')).toHaveTextContent('保留期限没有保存：Amai Hub 现在处理不了，请稍后再试。')
    expect(days('图像')).toHaveValue('60')
    expect((await settings()).imageRetentionDays).toBe(10)
  })

  test('without stored images there is nothing to limit', async () => {
    const { world, client } = await openPrivacy()
    world.adjust(SettingsService.method.getSettings, (reply) => {
      reply.settings!.storesImages = false
    })
    await client.invalidateQueries()
    await waitFor(() => expect(section('保留期限')).toHaveTextContent('图像不保存屏幕画面'))
    expect(screen.queryByRole('combobox', { name: '图像' })).toBeNull()
  })
})

describe('backups and storage', () => {
  test('turning backups off, and what they take', async () => {
    const { user } = await openPrivacy()
    const backup = section('定时备份')
    expect(backup).toHaveTextContent('保留最近 7 份 · 每 24 小时一份')
    expect(backup).toHaveTextContent('/Users/demo/Library/Application Support/Amai/backups')
    await waitFor(() => expect(backup).toHaveTextContent(/（现在约 [\d.]+ MB）/))
    await user.click(screen.getByRole('switch', { name: '定时备份' }))
    await waitFor(async () => expect((await settings()).backup).toMatchObject({ enabled: false, keep: 7, intervalHours: 24 }))
  })

  test('a hub without a backup directory cannot make backups', async () => {
    const { world, client } = await openPrivacy()
    world.adjust(SettingsService.method.getSettings, (reply) => {
      Object.assign(reply.settings!.backup!, { enabled: false, directory: '' })
    })
    await client.invalidateQueries()
    expect(await screen.findByText('Hub 没有配置备份目录，无法定时备份。')).toBeVisible()
    expect(screen.getByRole('switch', { name: '定时备份' })).toBeDisabled()
  })

  test('counts by level, and a refresh on demand', async () => {
    const { user, world } = await openPrivacy()
    const storage = section('存储概况')
    await waitFor(() => expect(storage).toHaveTextContent(/L0 低\d+ 个.*L1 中\d+ 个.*L2 高\d+ 个.*L3 极高\d+ 个.*L4 受保护\d+ 个.*未分类\d+ 个/))
    world.adjust(PrivacyService.method.getStatistics, (reply) => {
      reply.observations = 12345
      reply.blocksByLevel = [1, 2, 3, 4, 5]
      reply.fileBytes = 0n
    })
    await user.click(button('刷新', storage))
    await waitFor(() => expect(storage).toHaveTextContent('感知数据12,345 条'))
    expect(storage).toHaveTextContent('L4 受保护5 个')
    // 不知道大小时不写成 0。
    expect(storage).not.toHaveTextContent('数据库大小')
    expect(section('定时备份')).not.toHaveTextContent('现在约')
  })
})

test('the levels are explained on demand, including what the local rules protect', async () => {
  const { user } = await openPrivacy()
  await user.click(button('查看: 等级说明'))
  const dialog = await screen.findByRole('dialog', { name: '等级说明' })
  expect(dialog).toHaveTextContent('绝不发送给云端模型，也不会开放给助手或任何外部 Agent')
  expect(dialog).toHaveTextContent('没有字样可依据的敏感内容会漏掉')
  expect(within(dialog).getByRole('heading', { name: '财务' })).toBeInTheDocument()
  await user.click(button('关闭', dialog))
  await waitFor(() => expect(button('查看: 等级说明')).toHaveFocus())
})

test('while the hub cannot be reached, one message instead of one per section', async () => {
  await renderWithMock(<PrivacyPage />, { offline: '1' })
  expect(await screen.findByText('无法读取设置', {}, { timeout: 8000 })).toBeVisible()
  expect(screen.getAllByRole('alert')).toHaveLength(1)
  expect(screen.queryByText('永久保留')).toBeNull()
}, 10_000)
