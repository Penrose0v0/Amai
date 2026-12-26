import { create } from '@bufbuild/protobuf'
import { Code, ConnectError } from '@connectrpc/connect'
import { screen, waitFor } from '@testing-library/react'
import { describe, expect, it, onTestFinished } from 'vitest'
import { type PairingRequest, PairingRequestSchema, PairingService, PairingState } from '@/gen/amai/v1/pairing_pb'
import type { MockWorld } from '@/mock/world'
import { renderWithMock } from '@/test/render'
import { PairingWindow } from './pairing-window'

const { listPairingRequests, approvePairingRequest, denyPairingRequest } = PairingService.method
/** 页面隔 1.5 秒读一次。 */
const NEXT_POLL = { timeout: 2500 }
const button = (name: string) => screen.findByRole('button', { name })
const heading = (name: string) => screen.findByRole('heading', { name })

/** 请求的状态在别处变了：新设备输入了验证码、取消了，或另一台设备回答了。 */
const change = (world: MockWorld, edit: (request: PairingRequest) => void) => world.adjust(listPairingRequests, ({ requests }) => requests.forEach(edit))

describe('the pairing window', () => {
  it('asks, shows the code and tells when the device is connected', async () => {
    const { user, world } = await renderWithMock(<PairingWindow />)
    expect(await heading('「Demo Tablet」想要连接到 Amai')).toBeVisible()
    expect(screen.getByText(/^允许之后，它可以查看、修改和删除你的全部记忆与屏幕记录/)).toBeVisible()
    // 窗口可能在用户打字时弹出来：没有哪个按钮等着回车。
    expect(document.body).toHaveFocus()
    await user.keyboard('{Enter} ')
    expect(screen.getByRole('heading', { name: '「Demo Tablet」想要连接到 Amai' })).toBeVisible()

    await user.click(await button('允许'))
    expect(await heading('在「Demo Tablet」上输入验证码')).toBeVisible()
    expect(screen.getByText('K7QM-3XPD')).toBeVisible()
    expect(screen.getByText('不要把验证码告诉别人。18:05 之前有效。')).toBeVisible()
    expect(screen.queryByRole('button')).not.toBeInTheDocument()

    change(world, (request) => (request.state = PairingState.COMPLETED))
    expect(await screen.findByRole('heading', { name: '「Demo Tablet」已连接' }, NEXT_POLL)).toBeVisible()
    expect(screen.getByText('可以在设置的「设备」里查看或移除它。')).toBeVisible()
    expect(world.opened).toEqual([])
    await user.click(await button('好'))
    await waitFor(() => expect(world.opened).toEqual(['dismissed:mock-request']))
    expect(screen.queryByRole('heading')).not.toBeInTheDocument()
  })

  it('denies and closes', async () => {
    const { user, world } = await renderWithMock(<PairingWindow />)
    await user.click(await button('不允许'))
    await waitFor(() => expect(world.opened).toEqual(['dismissed:mock-request']))
    expect(screen.queryByRole('heading')).not.toBeInTheDocument()
  })

  it('closes even when the refusal does not reach the hub', async () => {
    const { user, world } = await renderWithMock(<PairingWindow />)
    world.fail(denyPairingRequest, new ConnectError('', Code.Unavailable))
    await user.click(await button('不允许'))
    await waitFor(() => expect(world.opened).toEqual(['dismissed:mock-request']))
  })

  it('says when the request was already over', async () => {
    const { user, world } = await renderWithMock(<PairingWindow />)
    world.fail(approvePairingRequest, new ConnectError('pairing_closed', Code.FailedPrecondition))
    await user.click(await button('允许'))
    expect(await heading('「Demo Tablet」没有连接')).toBeVisible()
    expect(screen.getByText('请求已经失效，请在新设备上重新开始。')).toBeVisible()
    await user.click(await button('好'))
    await waitFor(() => expect(world.opened).toEqual(['dismissed:mock-request']))
  })

  it.each([
    [PairingState.FAILED, '验证码输错的次数太多，请在新设备上重新开始。'],
    [PairingState.EXPIRED, '验证码已过期，请在新设备上重新开始。'],
  ])('says why the device was not connected (state %i)', async (state, reason) => {
    const { user, world } = await renderWithMock(<PairingWindow />)
    await user.click(await button('允许'))
    await screen.findByText('K7QM-3XPD')
    change(world, (request) => (request.state = state))
    expect(await screen.findByText(reason, undefined, NEXT_POLL)).toBeVisible()
    expect(await heading('「Demo Tablet」没有连接')).toBeVisible()
  })

  it('does not stay open for a request that was answered on another device', async () => {
    const { world } = await renderWithMock(<PairingWindow />)
    await heading('「Demo Tablet」想要连接到 Amai')
    change(world, (request) => (request.state = PairingState.APPROVED))
    await waitFor(() => expect(world.opened).toEqual(['dismissed:mock-request']), NEXT_POLL)
    expect(screen.queryByRole('heading')).not.toBeInTheDocument()
  })

  it('asks about one device at a time', async () => {
    const { user, world } = await renderWithMock(<PairingWindow />)
    await heading('「Demo Tablet」想要连接到 Amai')
    world.adjust(listPairingRequests, ({ requests }) => requests.push(create(PairingRequestSchema, { requestId: 'second', deviceName: 'Demo Phone', state: PairingState.PENDING })))
    await new Promise((resolve) => setTimeout(resolve, 1700))
    expect(await heading('「Demo Tablet」想要连接到 Amai')).toBeVisible()
    await user.click(await button('不允许'))
    expect(await screen.findByRole('heading', { name: '「Demo Phone」想要连接到 Amai' }, NEXT_POLL)).toBeVisible()
  })

  it('asks only about the request in its address', async () => {
    window.history.replaceState(null, '', '?request=mock-request')
    onTestFinished(() => window.history.replaceState(null, '', '/'))
    const { user, world } = await renderWithMock(<PairingWindow />, { delay: '20' })
    world.adjust(listPairingRequests, ({ requests }) => requests.push(create(PairingRequestSchema, { requestId: 'second', deviceName: 'Demo Phone', state: PairingState.PENDING })))
    // 有更新的请求也不换：外壳会为它另开一个窗口。
    expect(await heading('「Demo Tablet」想要连接到 Amai')).toBeVisible()
    await user.click(await button('不允许'))
    await waitFor(() => expect(world.opened).toEqual(['dismissed:mock-request']))
    await new Promise((resolve) => setTimeout(resolve, 1700))
    expect(screen.queryByRole('heading')).not.toBeInTheDocument()
    expect(world.opened).toEqual(['dismissed:mock-request'])
  })

  it('shortens a long name so that the warning stays in view', async () => {
    const { world } = await renderWithMock(<PairingWindow />, { delay: '20' })
    change(world, (request) => (request.deviceName = '很'.repeat(60)))
    expect(await heading(`「${'很'.repeat(40)}…」想要连接到 Amai`)).toBeVisible()
  })

  it('keeps what it shows while the hub cannot be reached', async () => {
    const { user, world } = await renderWithMock(<PairingWindow />)
    await user.click(await button('允许'))
    await screen.findByText('K7QM-3XPD')
    world.setReachable(false)
    await new Promise((resolve) => setTimeout(resolve, 1700))
    expect(screen.getByText('K7QM-3XPD')).toBeVisible()
    expect(screen.queryByRole('alert')).not.toBeInTheDocument()
  })

  it('says when the request cannot be read, and goes on once it can', async () => {
    const { world } = await renderWithMock(<PairingWindow />, { offline: '1' })
    expect(await screen.findByRole('alert')).toHaveTextContent('暂时连不上 Amai Hub，连上之后会自动恢复。')
    world.setReachable(true)
    expect(await screen.findByRole('heading', { name: '「Demo Tablet」想要连接到 Amai' }, NEXT_POLL)).toBeVisible()
  })
})
