import { create } from '@bufbuild/protobuf'
import { Code, ConnectError } from '@connectrpc/connect'
import { screen, waitFor, within } from '@testing-library/react'
import { describe, expect, test } from 'vitest'
import { ExcludedWindowsSchema, IssueAction, IssueKind, NodeService, PermissionKind, PermissionState, RecordingState } from '@/gen/amai/node/v1/node_pb'
import { renderWithMock } from '@/test/render'
import { section } from '../shared/testing'
import PerceptionPage from './perception'

const { SCREEN_RECORDING, ACCESSIBILITY } = PermissionKind
const { GRANTED, NOT_GRANTED } = PermissionState

test('shows the capture settings', async () => {
  await renderWithMock(<PerceptionPage />)
  const capture = within(section('屏幕采集'))
  expect(await capture.findByText('每 10 秒')).toBeInTheDocument()
  expect(await capture.findByText('全部 2 块')).toBeInTheDocument()
  expect(capture.getByText('最多 72 小时 · 2.15 GB')).toBeInTheDocument()
})

test('a short buffer is given in minutes', async () => {
  const { client, world } = await renderWithMock(<PerceptionPage />)
  world.adjust(NodeService.method.getPerceptionSettings, (reply) => {
    reply.intervalSeconds = 1
    reply.spoolMaxAgeSeconds = 600
  })
  await client.invalidateQueries()
  const capture = within(section('屏幕采集'))
  expect(await capture.findByText('最多 10 分钟 · 2.15 GB')).toBeInTheDocument()
  expect(capture.getByText('每秒')).toBeInTheDocument()
})

describe('permissions', () => {
  test('are requested from here, and the new state arrives by itself', async () => {
    const { user, world } = await renderWithMock(<PerceptionPage />, { onboarding: '1' })
    const permissions = within(await screen.findByRole('region', { name: '权限' }))
    expect(permissions.getByText('未授权')).toBeInTheDocument()
    expect(permissions.getByText('未授权（可选）')).toBeInTheDocument()
    const [screenRecording, accessibility] = permissions.getAllByRole('button', { name: '申请权限' })
    await user.click(accessibility!)
    expect(await permissions.findByText('已授权')).toBeInTheDocument()
    // 屏幕录制要重新启动才生效：不能只写"已授权"。
    await user.click(screenRecording!)
    expect(await permissions.findByText('已授权，重新启动后生效')).toBeInTheDocument()
    expect(permissions.queryByRole('button', { name: '申请权限' })).not.toBeInTheDocument()
    await user.click(permissions.getByRole('button', { name: '重新启动' }))
    await waitFor(() => expect(world.opened).toEqual(['relaunch']))
  })

  test('the system settings can be opened for each of them', async () => {
    const { user, world } = await renderWithMock(<PerceptionPage />)
    const permissions = within(await screen.findByRole('region', { name: '权限' }))
    expect(permissions.getAllByText('已授权')).toHaveLength(2)
    for (const button of permissions.getAllByRole('button', { name: '系统设置…' })) await user.click(button)
    await waitFor(() => expect(world.opened).toEqual(['permission:SCREEN_RECORDING', 'permission:ACCESSIBILITY']))
  })

  test('a request that failed is reported next to it', async () => {
    const { user, world } = await renderWithMock(<PerceptionPage />)
    world.report({ permissions: [SCREEN_RECORDING, ACCESSIBILITY].map((kind) => ({ kind, state: kind === ACCESSIBILITY ? NOT_GRANTED : GRANTED })) })
    world.fail(NodeService.method.requestPermission, new ConnectError('no', Code.Internal))
    await user.click(await screen.findByRole('button', { name: '申请权限' }))
    expect(await within(section('权限')).findByRole('alert')).toBeInTheDocument()
  })

  test('are not mentioned on Windows', async () => {
    await renderWithMock(<PerceptionPage />, { platform: 'windows' })
    expect(await screen.findByText('KeePass.exe')).toBeInTheDocument()
    expect(screen.queryByRole('region', { name: '权限' })).not.toBeInTheDocument()
  })
})

describe('what is not recorded', () => {
  test('lists the excluded apps and is honest about private windows', async () => {
    const { user, world } = await renderWithMock(<PerceptionPage />)
    const excluded = within(section('不记录的内容'))
    expect(await excluded.findByText('Bitwarden')).toBeInTheDocument()
    expect(excluded.getByText(/按浏览器给窗口的名称识别无痕窗口，可能认不出来/)).toBeInTheDocument()
    expect(excluded.getByText('标题里有「Payroll」的窗口')).toBeInTheDocument()
    expect(excluded.getAllByText('不记录')).toHaveLength(7)
    await user.click(excluded.getByRole('button', { name: '显示配置文件' }))
    await waitFor(() => expect(world.opened).toEqual(['folder:CONFIG']))
  })

  test('shows what the configuration file says about windows', async () => {
    const { world } = await renderWithMock(<PerceptionPage />)
    world.adjust(NodeService.method.getPerceptionSettings, (settings) => {
      settings.excludesPrivateWindows = false
      settings.excludedWindows = [
        create(ExcludedWindowsSchema, { app: 'Editor', titleContains: 'Payroll' }),
        create(ExcludedWindowsSchema, { app: 'Ledger' }),
      ]
    })
    const excluded = within(section('不记录的内容'))
    expect(await excluded.findByText('会记录')).toBeInTheDocument()
    expect(excluded.getByText('Editor：标题里有「Payroll」的窗口')).toBeInTheDocument()
    expect(excluded.getByText('Ledger')).toBeInTheDocument()
  })

  test('says when the list may be incomplete', async () => {
    const { world } = await renderWithMock(<PerceptionPage />)
    const issue = { kind: IssueKind.CONFIG, actions: [IssueAction.REVEAL_CONFIG] }
    world.report({ recording: { state: RecordingState.RUNNING }, issues: [{ ...issue, configProblems: [{ item: 'spool.maxBytes' }] }] })
    await screen.findByText('Bitwarden')
    expect(screen.queryByText(/按默认的名单排除/)).not.toBeInTheDocument()
    world.report({ issues: [{ ...issue, configProblems: [{ item: 'exclusions' }] }] })
    expect(await within(section('不记录的内容')).findByText(/现在按默认的名单排除/)).toBeInTheDocument()
  })
})
