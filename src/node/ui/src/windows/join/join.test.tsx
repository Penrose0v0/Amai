import { Code, ConnectError } from '@connectrpc/connect'
import { act, screen, waitFor, within } from '@testing-library/react'
import type { UserEvent } from '@testing-library/user-event'
import { useState } from 'react'
import { beforeEach, describe, expect, it, vi, type MockInstance } from 'vitest'
import { DeviceService } from '@/gen/amai/node/v1/devices_pb'
import { NodeService } from '@/gen/amai/node/v1/node_pb'
import { PAIRING_CODE } from '@/mock/services/hub'
import { renderWithMock } from '@/test/render'
import { fill } from '@/windows/settings/shared/testing'
import { JoinHubDialog } from './join-dialog'
import { JoinWindow } from './join-window'

/** 代替真的关闭：jsdom 会拆掉整个窗口。 */
let closeWindow: MockInstance<typeof window.close>
beforeEach(() => {
  closeWindow = vi.spyOn(window, 'close').mockImplementation(() => undefined)
})

const button = (name: string) => screen.getByRole('button', { name })
const codeField = () => screen.findByRole('textbox', { name: '验证码' })

async function request(user: UserEvent, address: string) {
  await fill(user, '地址', address)
  await user.keyboard('{Enter}')
}

function Reopenable() {
  const [opening, setOpening] = useState(1)
  return (
    <>
      <button onClick={() => setOpening(opening + 1)}>reopen</button>
      <JoinWindow key={opening} />
    </>
  )
}

describe('joining the hub on another device', () => {
  it('goes from the address over the code to the restart', async () => {
    const { user, world } = await renderWithMock(<JoinWindow />)
    const address = await screen.findByRole('textbox', { name: '地址' })
    expect(address).toHaveFocus()
    expect(button('下一步')).toBeDisabled()

    await request(user, '192.168.1.5')
    expect(await screen.findByText('正在连接…')).toBeVisible()
    expect(address).toHaveAttribute('readonly')
    expect(button('下一步')).toBeDisabled()

    expect(await screen.findByText('请在「Demo Hub」上允许这台 Mac 连接。允许之后，那边会显示一个验证码。')).toBeVisible()
    expect(screen.getByRole('status')).toHaveTextContent('正在等待确认…')

    const code = await codeField()
    expect(code).toHaveFocus()
    expect(button('配对')).toBeDisabled()
    await user.type(code, 'ABCD-EFG')
    expect(button('配对')).toBeDisabled()
    await user.type(code, 'H{Enter}')
    expect(await screen.findByText('正在核对…')).toBeVisible()

    // 输错了：清空，光标还在里面，可以直接重新输入。
    expect(await screen.findByRole('alert')).toHaveTextContent('验证码不对，还可以再试 2 次。')
    expect(code).toHaveValue('')
    expect(code).toHaveFocus()
    // 不区分大小写，也不用输入连字符。
    await user.type(code, PAIRING_CODE.replace('-', '').toLowerCase())
    await user.click(button('配对'))

    expect(await screen.findByText('已与「Demo Hub」配对')).toBeVisible()
    expect(screen.queryByRole('button', { name: '取消' })).not.toBeInTheDocument()
    expect(button('重新启动 Amai')).toHaveFocus()
    // 已经配对了，Esc 不能把它作废。
    await user.keyboard('{Escape}')
    expect(closeWindow).not.toHaveBeenCalled()
    await user.keyboard('{Enter}')
    await waitFor(() => expect(closeWindow).toHaveBeenCalledOnce())
    expect(world.opened).toEqual(['relaunch'])
  })

  it.each([
    ['not an address', '地址的格式不对。可以输入 IP 地址或主机名，例如 192.168.1.5。'],
    ['unreachable.local', /^连不上这个地址。请确认两台 Mac 在同一个网络/],
    ['busy.local', '那台 Mac 暂时不接受新的请求（刚拒绝过，或请求太多）。几分钟后再试。'],
    ['outdated.local', '那台 Mac 上的 Amai 版本太旧，请先更新。'],
    ['denied.local', '对方没有允许这台 Mac 连接。'],
    ['expired.local', '请求已过期，请重新开始。'],
  ])('says why %s could not be joined, and lets the address be corrected', async (address, reason) => {
    const { user } = await renderWithMock(<JoinWindow />)
    await request(user, address)
    expect(await screen.findByRole('alert')).toHaveTextContent(reason)
    expect(screen.getByRole('textbox', { name: '地址' })).toHaveValue(address)
    // 改过之后重新开始，上一次的原因不再显示。
    await request(user, '192.168.1.5')
    expect(await screen.findByText('正在等待确认…')).toBeVisible()
    expect(screen.queryByRole('alert')).not.toBeInTheDocument()
  })

  it.each([
    ['impostor.local', '无法确认对方就是你要连接的 Mac，没有完成配对。请检查地址后重新开始。'],
    ['keychain.local', '没能把这台 Mac 的密钥保存到钥匙串，没有完成配对。'],
    ['broken.local', '配对没有完成，请重新开始。'],
  ])('starts over when the pairing with %s fails after the code', async (address, reason) => {
    const { user } = await renderWithMock(<JoinWindow />)
    await request(user, address)
    await user.type(await codeField(), `${PAIRING_CODE}{Enter}`)
    expect(await screen.findByRole('alert')).toHaveTextContent(reason)
    expect(screen.getByRole('textbox', { name: '地址' })).toHaveValue(address)
  })

  it('starts over after too many wrong codes', async () => {
    const { user } = await renderWithMock(<JoinWindow />)
    await request(user, '192.168.1.5')
    const code = await codeField()
    for (const left of ['2', '1']) {
      await user.type(code, 'AAAA-AAAA{Enter}')
      expect(await screen.findByText(`验证码不对，还可以再试 ${left} 次。`)).toBeVisible()
    }
    await user.type(code, 'AAAA-AAAA{Enter}')
    expect(await screen.findByText('验证码输错的次数太多，请重新开始。')).toBeVisible()
    await request(user, '192.168.1.5')
    expect(await codeField()).toHaveValue('')
  })

  it('keeps the code when only the network dropped while it was checked', async () => {
    const { user } = await renderWithMock(<JoinWindow />)
    await request(user, 'flaky.local')
    const code = await codeField()
    await user.type(code, `${PAIRING_CODE}{Enter}`)
    expect(await screen.findByRole('alert')).toHaveTextContent(/^连不上这个地址/)
    expect(code).toHaveValue(PAIRING_CODE)
    await user.click(button('配对'))
    expect(await screen.findByText('已与「Demo Hub」配对')).toBeVisible()
  })

  it.each([
    ['the button', (user: UserEvent) => user.click(button('取消'))],
    ['Escape', (user: UserEvent) => user.keyboard('{Escape}')],
  ])('is given up with %s, and only then closes its window', async (_, give) => {
    const { user, world } = await renderWithMock(<JoinWindow />)
    await request(user, '192.168.1.5')
    await screen.findByText('正在等待确认…')
    world.fail(DeviceService.method.cancelJoin, new ConnectError('', Code.Internal))
    await give(user)
    // 没有送到也关：请求会自己过期。
    await waitFor(() => expect(closeWindow).toHaveBeenCalledOnce())
    world.recover(DeviceService.method.cancelJoin)
    await give(user)
    await waitFor(() => expect(closeWindow).toHaveBeenCalledTimes(2))
    expect(screen.getByRole('textbox', { name: '地址' })).toHaveValue('192.168.1.5')
    // 放弃的那一次之后得到什么结果都不再显示。
    await new Promise((resolve) => setTimeout(resolve, 200))
    expect(screen.queryByRole('textbox', { name: '验证码' })).not.toBeInTheDocument()
  })

  it('cannot be given up while the code is checked', async () => {
    const { user } = await renderWithMock(<JoinWindow />)
    await request(user, '192.168.1.5')
    await user.type(await codeField(), `${PAIRING_CODE}{Enter}`)
    await screen.findByText('正在核对…')
    expect(button('取消')).toBeDisabled()
    await user.keyboard('{Escape}')
    expect(await screen.findByText('已与「Demo Hub」配对')).toBeVisible()
    expect(closeWindow).not.toHaveBeenCalled()
  })

  it('is still at the same step when the window is opened again', async () => {
    const { user } = await renderWithMock(<Reopenable />)
    await request(user, '192.168.1.5')
    await user.type(await codeField(), 'K7QM')
    await user.click(button('reopen'))
    expect(await codeField()).toHaveValue('')
    expect(screen.getByText('输入「Demo Hub」上显示的验证码。')).toBeVisible()
  })

  it('says when the restart was not accepted', async () => {
    const { user, world } = await renderWithMock(<JoinWindow />)
    await request(user, '192.168.1.5')
    await user.type(await codeField(), `${PAIRING_CODE}{Enter}`)
    const restart = await screen.findByRole('button', { name: '重新启动 Amai' })
    world.fail(NodeService.method.relaunch, new ConnectError('', Code.Internal))
    await user.click(restart)
    expect(await screen.findByRole('alert')).toHaveTextContent('出错了，请重试。')
    world.recover(NodeService.method.relaunch)
    await user.click(restart)
    await waitFor(() => expect(world.opened).toEqual(['relaunch']))
  })
})

function Opener() {
  const [open, setOpen] = useState(false)
  return (
    <>
      <button onClick={() => setOpen(true)}>open</button>
      <JoinHubDialog open={open} onOpenChange={setOpen} />
    </>
  )
}

describe('the join dialog', () => {
  const dialog = () => screen.findByRole('dialog', { name: '连接到另一台 Mac 上的 Amai' })

  it('cancels with Escape, returns the focus and starts afresh next time', async () => {
    const { user } = await renderWithMock(<Opener />)
    await user.click(button('open'))
    const field = await within(await dialog()).findByRole('textbox', { name: '地址' })
    expect(field).toHaveFocus()
    await user.type(field, 'unreachable.local{Enter}')
    await screen.findByRole('alert')
    await user.keyboard('{Escape}')
    await waitFor(() => expect(screen.queryByRole('dialog')).not.toBeInTheDocument())
    await waitFor(() => expect(button('open')).toHaveFocus())

    await user.click(button('open'))
    expect(await within(await dialog()).findByRole('textbox', { name: '地址' })).toHaveValue('')
    expect(screen.queryByRole('alert')).not.toBeInTheDocument()
    await user.click(button('取消'))
    await waitFor(() => expect(screen.queryByRole('dialog')).not.toBeInTheDocument())
  })

  it('stays open while it waits, checks the code and is done', async () => {
    const { user } = await renderWithMock(<Opener />)
    await user.click(button('open'))
    await dialog()
    await request(user, '192.168.1.5')
    await screen.findByText('正在等待确认…')
    // 误点一下外面，不作废正在进行的过程。
    await user.click(document.querySelector('.bg-scrim')!)
    expect(await dialog()).toBeVisible()

    await user.type(await codeField(), `${PAIRING_CODE}{Enter}`)
    await screen.findByText('正在核对…')
    expect(button('取消')).toBeDisabled()
    await user.keyboard('{Escape}')
    expect(await dialog()).toBeVisible()

    await screen.findByText('已与「Demo Hub」配对')
    await user.keyboard('{Escape}')
    expect(await dialog()).toBeVisible()
    await user.click(button('重新启动 Amai'))
    await waitFor(() => expect(screen.queryByRole('dialog')).not.toBeInTheDocument())
  })
})

it('suggests the address of the hub it was connected to before', async () => {
  const { user, world } = await renderWithMock(<JoinWindow />, { remote: '1' })
  const field = await screen.findByRole('textbox', { name: '地址' })
  expect(field).toHaveValue('192.0.2.10:7419')
  await user.clear(field)
  expect(button('下一步')).toBeDisabled()
  act(() => world.fail(DeviceService.method.startJoin, new ConnectError('', Code.Internal)))
  await user.type(field, '192.0.2.11{Enter}')
  expect(await screen.findByRole('alert')).toHaveTextContent('出错了，请重试。')
})
