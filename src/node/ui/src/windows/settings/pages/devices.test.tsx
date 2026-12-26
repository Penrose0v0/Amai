import { Code, ConnectError } from '@connectrpc/connect'
import { screen, waitFor, within } from '@testing-library/react'
import type { UserEvent } from '@testing-library/user-event'
import { beforeEach, describe, expect, it, vi } from 'vitest'
import { DeviceService, NetworkAccessError } from '@/gen/amai/node/v1/devices_pb'
import { HubPhase, NodeService } from '@/gen/amai/node/v1/node_pb'
import { PairingService } from '@/gen/amai/v1/pairing_pb'
import { renderWithMock } from '@/test/render'
import { choose, fill, section } from '../shared/testing'
import DevicesPage from './devices'

const { getNetworkAccess, setNetworkAccess, switchHub, changeHubAddress, listSetAsideRecords, recoverSetAsideRecords, discardSetAsideRecords } = DeviceService.method
const { listDevices, revokeDevice } = PairingService.method
const internal = () => new ConnectError('', Code.Internal)

const button = (name: string) => screen.getByRole('button', { name })
const confirm = async (user: UserEvent, title: string, label: string) => user.click(within(await screen.findByRole('alertdialog', { name: title })).getByRole('button', { name: label }))
const noDialog = () => waitFor(() => expect(screen.queryByRole('alertdialog')).not.toBeInTheDocument())

beforeEach(() => {
  vi.spyOn(console, 'error').mockImplementation((...args) => {
    throw new Error(args.map(String).join(' '))
  })
})

describe('letting other devices connect', () => {
  const accept = () => screen.findByRole('switch', { name: '允许其他设备连接' })

  it('is off until it is switched on, and then says what to type on the new device', async () => {
    const { user } = await renderWithMock(<DevicesPage />)
    expect(await accept()).not.toBeChecked()
    expect(screen.queryByRole('combobox', { name: '网络' })).not.toBeInTheDocument()
    await user.click(await accept())
    expect(await accept()).toBeChecked()
    expect(await screen.findByText('192.0.2.10:7419')).toBeVisible()
    expect(section('这台 Mac')).toHaveTextContent(/在新设备上输入192\.0\.2\.10:7419198\.51\.100\.7:7419demo-mac\.local:7419/)

    await user.click(await accept())
    await waitFor(() => expect(screen.queryByText('192.0.2.10:7419')).not.toBeInTheDocument())
    expect(await accept()).not.toBeChecked()
  })

  it('can be limited to one network, and changed to another one', async () => {
    const { user } = await renderWithMock(<DevicesPage />)
    await user.click(await accept())
    await screen.findByText('192.0.2.10:7419')
    await choose(user, '网络', '192.0.2.10')
    await waitFor(() => expect(screen.queryByText('demo-mac.local:7419')).not.toBeInTheDocument())
    expect(screen.getByText('192.0.2.10:7419')).toBeVisible()
    await choose(user, '网络', '198.51.100.7')
    expect(await screen.findByText('198.51.100.7:7419')).toBeVisible()
    await choose(user, '网络', '所有网络')
    expect(await screen.findByText('demo-mac.local:7419')).toBeVisible()
  })

  it('offers networks, not host names', async () => {
    const { user, world } = await renderWithMock(<DevicesPage />)
    // 选过的网络现在没有连上，也还在列表里。
    world.adjust(getNetworkAccess, ({ access }) => Object.assign(access!, { networks: ['192.0.2.10', '2001:db8::7'], host: '203.0.113.5' }))
    await user.click(await accept())
    await user.click(await screen.findByRole('combobox', { name: '网络' }))
    expect((await screen.findAllByRole('option')).map((option) => option.textContent)).toEqual(['所有网络', '192.0.2.10', '2001:db8::7', '203.0.113.5'])
  })

  it.each([
    [NetworkAccessError.ADDRESS_UNAVAILABLE, '这个地址现在用不了（网络没有连上，或端口被其他程序占用）。Amai 会自动重试。'],
    [NetworkAccessError.HUB_UNREACHABLE, '连不上 Amai Hub。'],
  ])('says why nobody can connect at the moment (error %i)', async (error, reason) => {
    const { user, world } = await renderWithMock(<DevicesPage />)
    world.adjust(getNetworkAccess, ({ access }) => (access!.error = error))
    await user.click(await accept())
    expect(await within(section('这台 Mac')).findByRole('alert')).toHaveTextContent(reason)
    expect(screen.queryByText('在新设备上输入')).not.toBeInTheDocument()
    expect(screen.getByRole('combobox', { name: '网络' })).toBeEnabled()
  })

  it('does not give an address before the hub listens', async () => {
    const { user, world } = await renderWithMock(<DevicesPage />)
    world.adjust(getNetworkAccess, ({ access }) => (access!.listening = ''))
    await user.click(await accept())
    expect(await screen.findByRole('combobox', { name: '网络' })).toBeVisible()
    expect(screen.queryByText('在新设备上输入')).not.toBeInTheDocument()
  })

  it('goes back when the change was not accepted', async () => {
    const { user, world } = await renderWithMock(<DevicesPage />)
    world.fail(setNetworkAccess, internal())
    await user.click(await accept())
    expect(await screen.findByRole('alert')).toHaveTextContent('出错了，请重试。')
    expect(await accept()).not.toBeChecked()
  })

  it('is not offered when somebody else runs the hub', async () => {
    const { world, client } = await renderWithMock(<DevicesPage />)
    await accept()
    world.adjust(getNetworkAccess, ({ access }) => (access!.managesHub = false))
    await client.invalidateQueries()
    await waitFor(() => expect(screen.queryByRole('switch')).not.toBeInTheDocument())
    expect(screen.getByRole('button', { name: '连接…' })).toBeVisible()
  })

  it('can be read again after a failure', async () => {
    const { user, world } = await renderWithMock(<DevicesPage />, { delay: '20' })
    world.fail(getNetworkAccess, internal())
    const alert = await within(await screen.findByRole('region', { name: '这台 Mac' })).findByRole('alert')
    expect(alert).toHaveTextContent('出错了，请重试。')
    world.recover(getNetworkAccess)
    await user.click(within(section('这台 Mac')).getByRole('button', { name: '重试' }))
    expect(await accept()).toBeVisible()
  })
})

describe('using the hub on another device', () => {
  it('opens the join dialog', async () => {
    const { user } = await renderWithMock(<DevicesPage />)
    await user.click(await screen.findByRole('button', { name: '连接…' }))
    const dialog = await screen.findByRole('dialog', { name: '连接到另一台 Mac 上的 Amai' })
    expect(await within(dialog).findByRole('textbox', { name: '地址' })).toHaveFocus()
    // 从来没有配对过：没有可以接回去的。
    expect(screen.queryByText('重新连接…')).not.toBeInTheDocument()
    await user.keyboard('{Escape}')
    await waitFor(() => expect(screen.queryByRole('dialog')).not.toBeInTheDocument())
    await waitFor(() => expect(button('连接…')).toHaveFocus())
  })

  it('switches to the own hub and back without pairing again', async () => {
    const { user, world } = await renderWithMock(<DevicesPage />, { remote: '1' })
    await user.click(await screen.findByRole('button', { name: '断开…' }))
    await confirm(user, '改用这台 Mac 上的 Amai？', '重新启动 Amai')
    await noDialog()
    expect(world.opened).toEqual(['relaunch'])

    expect(await screen.findByText('192.0.2.10:7419')).toBeVisible()
    await user.click(await screen.findByRole('button', { name: '重新连接…' }))
    await confirm(user, '重新连接到「Demo Hub」？', '重新启动 Amai')
    expect(await screen.findByRole('region', { name: '「Demo Hub」上的 Amai' })).toBeVisible()
    expect(world.opened).toEqual(['relaunch', 'relaunch'])
  })

  it('says when switching failed, and forgets it when the dialog is closed', async () => {
    const { user, world } = await renderWithMock(<DevicesPage />, { remote: '1' })
    world.fail(switchHub, internal())
    await user.click(await screen.findByRole('button', { name: '断开…' }))
    await confirm(user, '改用这台 Mac 上的 Amai？', '重新启动 Amai')
    expect(await screen.findByRole('alert')).toHaveTextContent('出错了，请重试。')
    await user.click(button('取消'))
    await noDialog()
    await user.click(button('断开…'))
    expect(await screen.findByRole('alertdialog')).toBeVisible()
    expect(screen.queryByRole('alert')).not.toBeInTheDocument()
  })
})

describe('the connection to the hub on another device', () => {
  const connection = () => screen.findByRole('region', { name: '「Demo Hub」上的 Amai' })
  const status = async () => within(await connection()).findByRole('status')

  it('is shown instead of the settings for the own hub', async () => {
    await renderWithMock(<DevicesPage />, { remote: '1' })
    expect(await status()).toHaveTextContent('已连接')
    expect(within(await connection()).getByText('192.0.2.10:7419')).toBeVisible()
    expect(screen.queryByRole('switch')).not.toBeInTheDocument()
    expect(screen.queryByRole('button', { name: '连接…' })).not.toBeInTheDocument()
    expect(screen.queryByText('重新配对')).not.toBeInTheDocument()
    expect(within(await connection()).queryByRole('button', { name: '重试' })).not.toBeInTheDocument()
  })

  it('can be tried again when the hub does not answer', async () => {
    const { user, world } = await renderWithMock(<DevicesPage />, { remote: '1', offline: '1' })
    expect(await status()).toHaveTextContent('连不上')
    expect(within(await connection()).getByText('连不上「Demo Hub」上的 Amai Hub。屏幕记录先保存在这台 Mac 上，连上之后自动补传。')).toBeVisible()
    world.fail(NodeService.method.retryHubConnection, internal())
    await user.click(within(await connection()).getByRole('button', { name: '重试' }))
    expect(await within(await connection()).findByText('出错了，请重试。')).toBeVisible()
    world.recover(NodeService.method.retryHubConnection)
    await user.click(within(await connection()).getByRole('button', { name: '重试' }))
    await waitFor(async () => expect(await status()).toHaveTextContent('正在连接…'))
  })

  it.each([
    [HubPhase.NEEDS_PAIRING, '「Demo Hub」上的 Amai Hub 不再接受这台 Mac，需要重新配对。'],
    [HubPhase.IDENTITY_CHANGED, '这个地址上的不是配对时的 Amai Hub。如果那台 Mac 重装过 Amai，请重新配对。'],
  ])('can be paired again (phase %i)', async (phase, reason) => {
    const { user, world } = await renderWithMock(<DevicesPage />, { remote: '1' })
    world.node.set({ ...world.node.value, hub: phase })
    expect(await screen.findByText(reason)).toBeVisible()
    expect(await status()).toHaveTextContent('需要重新配对')
    await user.click(button('开始…'))
    // 多半还是同一个地址。
    expect(await screen.findByRole('textbox', { name: '地址' })).toHaveValue('192.0.2.10:7419')
  })

  it('says when the hub is too old to take the records of this device', async () => {
    const { world } = await renderWithMock(<DevicesPage />, { remote: '1' })
    expect(await status()).toHaveTextContent('已连接')
    world.report({ hub: { phase: HubPhase.CONNECTED, remote: true, name: 'Demo Hub', address: '192.0.2.10:7419', needsUpdate: true } })
    expect(await screen.findByText(/^「Demo Hub」上的 Amai 版本太旧，还收不下这台 Mac 的记录。/)).toBeVisible()
    expect(await status()).toHaveTextContent('已连接（需要更新）')
    expect(screen.queryByRole('button', { name: '重试' })).not.toBeInTheDocument()
  })

  it('says when the versions do not fit, which pairing again would not solve', async () => {
    const { world } = await renderWithMock(<DevicesPage />, { remote: '1' })
    world.node.set({ ...world.node.value, hub: HubPhase.INCOMPATIBLE })
    expect(await screen.findByText('Hub 的版本（0.5.0）与这个 App 不兼容。')).toBeVisible()
    expect(await status()).toHaveTextContent('版本不兼容')
    expect(screen.queryByText('重新配对')).not.toBeInTheDocument()

    expect(screen.getByText('那台 Mac 上的 Amai 版本太旧，请先更新。')).toBeVisible()
    world.report({ appVersion: '0.4.11' })
    expect(await screen.findByText('这台 Mac 上的 Amai 版本太旧，请先更新。')).toBeVisible()
  })
})

describe('the address of the hub on another device', () => {
  const edit = async (user: UserEvent) => {
    await user.click(await screen.findByRole('button', { name: '更改…' }))
    return screen.findByRole<HTMLInputElement>('textbox', { name: '地址' })
  }

  it('can be changed when the device got another one', async () => {
    const { user, world } = await renderWithMock(<DevicesPage />, { remote: '1' })
    const field = await edit(user)
    expect(field).toHaveFocus()
    expect(field).toHaveValue('192.0.2.10:7419')
    expect(button('保存')).toBeDisabled()
    await user.clear(field)
    expect(button('保存')).toBeDisabled()
    await user.type(field, '192.0.2.44{Enter}')
    await waitFor(() => expect(button('取消')).toBeDisabled())
    expect(field).toHaveAttribute('readonly')
    expect(await screen.findByRole('button', { name: '更改…' })).toHaveFocus()
    expect(await screen.findByText('192.0.2.44')).toBeVisible()
    expect(world.opened).toEqual(['relaunch'])
  })

  it.each([
    ['not an address', '地址的格式不对。可以输入 IP 地址或主机名，例如 192.168.1.5。'],
    ['unreachable.local', /^连不上这个地址。请确认两台 Mac 在同一个网络/],
    ['impostor.local', '这个地址上的不是现在连接的 Hub。要换成它，请重新配对。'],
  ])('is not changed to %s', async (address, reason) => {
    const { user, world } = await renderWithMock(<DevicesPage />, { remote: '1' })
    await edit(user)
    await fill(user, '地址', address)
    await user.click(button('保存'))
    expect(await screen.findByRole('alert')).toHaveTextContent(reason)
    expect(screen.getByRole('textbox', { name: '地址' })).toHaveValue(address)
    expect(world.opened).toEqual([])
    // 放弃之后回到原来的地址，下次打开时也没有上一次的原因。
    await user.click(button('取消'))
    expect(screen.getByText('192.0.2.10:7419')).toBeVisible()
    expect(await edit(user)).toHaveValue('192.0.2.10:7419')
    expect(screen.queryByRole('alert')).not.toBeInTheDocument()
  })

  it('stays as it is with Escape, or when the change was not accepted', async () => {
    const { user, world } = await renderWithMock(<DevicesPage />, { remote: '1' })
    await user.type(await edit(user), '0{Escape}')
    expect(screen.getByText('192.0.2.10:7419')).toBeVisible()
    expect(button('更改…')).toHaveFocus()
    world.fail(changeHubAddress, internal())
    await user.type(await edit(user), '0{Enter}')
    expect(await screen.findByRole('alert')).toHaveTextContent('出错了，请重试。')
  })
})

describe('the paired devices', () => {
  const paired = () => screen.findByRole('region', { name: '已配对的设备' })

  it('lists this device first, without the hub itself and devices that were removed', async () => {
    await renderWithMock(<DevicesPage />, { remote: '1' })
    await screen.findByText('Demo Laptop')
    // 注册的先后是 Demo Hub、这台设备、Demo Laptop。
    expect(await paired()).toHaveTextContent('Demo Mac这台 MacDemo Hub上次连接：2分钟前移除…Demo Laptop上次连接：3小时前移除…')
  })

  it('does not put the last connection in the future when the clocks differ', async () => {
    const { world } = await renderWithMock(<DevicesPage />, { delay: '20' })
    world.adjust(listDevices, ({ devices }) => devices.forEach((device) => (device.lastSeenAt!.seconds += 4n * 3600n)))
    expect(await screen.findByText('上次连接：现在')).toBeVisible()
  })

  it('removes a device after a confirmation', async () => {
    const { user, world } = await renderWithMock(<DevicesPage />)
    await user.click(await screen.findByRole('button', { name: '移除…' }))
    world.fail(revokeDevice, internal())
    await confirm(user, '移除「Demo Laptop」？', '移除')
    expect(await screen.findByRole('alert')).toHaveTextContent('没有移除「Demo Laptop」，请稍后再试。')
    world.recover(revokeDevice)
    await confirm(user, '移除「Demo Laptop」？', '移除')
    await noDialog()
    await waitFor(() => expect(screen.queryByText('Demo Laptop')).not.toBeInTheDocument())
    expect(screen.getByText('Demo Mac')).toBeVisible()
  })

  it('keeps the list when it could not be read again', async () => {
    const { user, world, client } = await renderWithMock(<DevicesPage />)
    await screen.findByText('Demo Laptop')
    world.fail(listDevices, internal())
    await client.invalidateQueries()
    expect(await within(await paired()).findByRole('alert')).toHaveTextContent('出错了，请重试。')
    expect(screen.getByText('Demo Laptop')).toBeVisible()
    world.recover(listDevices)
    await user.click(within(await paired()).getByRole('button', { name: '重试' }))
    await waitFor(() => expect(screen.queryByRole('alert')).not.toBeInTheDocument())
  })
})

describe('the records that were set aside', () => {
  const records = () => screen.findByRole('region', { name: '还没上传的记录' })

  it('say where they came from', async () => {
    await renderWithMock(<DevicesPage />, { remote: '1' })
    expect(await records()).toHaveTextContent('1,284 条屏幕记录 · 214.7 MB2026年11月29日 18:00 – 2026年12月1日 18:00上一次配对时留下的')
    expect(await records()).toHaveTextContent('37 条屏幕记录 · 5.2 MB2026年10月25日 18:00–18:45原来要存到另一台 Mac')
  })

  it('are uploaded when they are recovered', async () => {
    const { user } = await renderWithMock(<DevicesPage />, { remote: '1' })
    await user.click(within(await records()).getAllByRole('button', { name: '恢复' })[0]!)
    expect(await screen.findByText('正在恢复…')).toBeVisible()
    for (const name of ['恢复', '删除…']) for (const control of screen.getAllByRole('button', { name })) expect(control).toBeDisabled()
    expect(await screen.findByText('已恢复 1,284 条，正在上传。')).toBeVisible()
    await waitFor(() => expect(screen.queryByText('1,284 条屏幕记录')).not.toBeInTheDocument())
    // 最后一份也恢复之后，结果还看得到。
    await user.click(button('恢复'))
    expect(await screen.findByText('已恢复 37 条，正在上传。')).toBeVisible()
    await waitFor(() => expect(screen.queryByText('37 条屏幕记录')).not.toBeInTheDocument())
    expect(await records()).toBeVisible()
  })

  it('stay when they could not be recovered completely', async () => {
    const { user, world } = await renderWithMock(<DevicesPage />, { remote: '1' })
    const text = '没有全部恢复，剩下的还在，可以再试一次。'
    world.adjust(recoverSetAsideRecords, (result) => (result.complete = false))
    await user.click(within(await records()).getAllByRole('button', { name: '恢复' })[0]!)
    expect(await screen.findByText(text)).toBeVisible()
    world.fail(recoverSetAsideRecords, internal())
    await user.click(button('恢复'))
    await screen.findByText(text)
    expect(screen.getByText('37 条屏幕记录')).toBeVisible()
  })

  it('are deleted after a confirmation', async () => {
    const { user, world } = await renderWithMock(<DevicesPage />, { remote: '1' })
    world.fail(discardSetAsideRecords, internal())
    await user.click(within(await records()).getAllByRole('button', { name: '删除…' })[1]!)
    await confirm(user, '删除还没上传的记录？', '删除 37 条')
    expect(await screen.findByRole('alert')).toHaveTextContent('没有删除，请稍后再试。')
    world.recover(discardSetAsideRecords)
    await confirm(user, '删除还没上传的记录？', '删除 37 条')
    await noDialog()
    expect(screen.queryByText('37 条屏幕记录')).not.toBeInTheDocument()
    expect(screen.getByText('1,284 条屏幕记录')).toBeVisible()
  })

  it('are not mentioned when there are none, or they cannot be read', async () => {
    const { world, client } = await renderWithMock(<DevicesPage />)
    await screen.findByText('Demo Mac')
    expect(screen.queryByText('还没上传的记录')).not.toBeInTheDocument()
    world.fail(listSetAsideRecords, internal())
    await client.invalidateQueries()
    await new Promise((resolve) => setTimeout(resolve, 50))
    expect(screen.queryByText('还没上传的记录')).not.toBeInTheDocument()
  })
})
