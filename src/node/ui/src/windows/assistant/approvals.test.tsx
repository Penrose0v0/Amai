/** 批准一项操作要用户看清楚、有意按下：对着整个面板，模拟的 Agent 与 Hub 提出要求。 */
import { timestampFromMs } from '@bufbuild/protobuf/wkt'
import { Code, ConnectError } from '@connectrpc/connect'
import { act, fireEvent, screen, waitFor, within } from '@testing-library/react'
import { expect, onTestFinished, test, vi } from 'vitest'
import { ApprovalChoice, AssistantService } from '@/gen/amai/node/v1/assistant_pb'
import { DeviceCapability } from '@/gen/amai/v1/device_control_pb'
import { NOW } from '@/test/setup'
import { renderWithMock } from '@/test/render'
import { AssistantWindow } from './assistant-window'

async function openPanel() {
  const view = await renderWithMock(<AssistantWindow />, { scale: 'empty', agent: 'remote' })
  const { assistant } = view.world
  await screen.findByRole('button', { name: '我今天做了什么' })
  return { ...view, assistant }
}

const command = (id: string, title: string, grant = '') => ({ id, source: { case: 'agent' as const, value: { kind: 'execute', machine: 'Studio', title, grant } } })
const click = (id: string) => ({
  id,
  source: {
    case: 'device' as const,
    value: {
      principal: 'external:mcp:amai-agent',
      deviceId: 'device-1',
      deviceName: 'Notebook',
      capability: DeviceCapability.INPUT,
      leaseSeconds: 600,
      operation: { action: { case: 'input' as const, value: { input: { case: 'click' as const, value: { x: 10, y: 20 } } } } },
    },
  },
})

const card = () => screen.getByRole('region')
const findCard = (name: string) => screen.findByRole('region', { name })
const choice = (name: string) => within(card()).getByRole('button', { name })
const input = () => screen.getByRole('textbox', { name: '问点什么…' })
/** 按钮开始响应。 */
const armed = () => waitFor(() => expect(choice('拒绝')).toBeEnabled(), { timeout: 3000 })

test('the buttons ignore clicks until the card has been there for a moment', async () => {
  const { assistant, user } = await openPanel()
  act(() => void assistant.request(command('1', 'make deploy')))
  await findCard('Agent 想在「Studio」上运行命令')
  const shownAt = performance.now()
  for (const name of ['拒绝', '允许一次']) {
    expect(choice(name)).toBeDisabled()
    fireEvent.click(choice(name))
  }
  await armed()
  expect(performance.now() - shownAt).toBeGreaterThan(500)
  expect(assistant.decisions).toEqual([])
  await user.click(choice('允许一次'))
  await waitFor(() => expect(assistant.decisions).toEqual([{ id: '1', choice: ApprovalChoice.ONCE }]))
  await waitFor(() => expect(screen.queryByRole('region')).not.toBeInTheDocument())
})

test('the moment starts when the panel is on screen, not while it is hidden', async () => {
  const { assistant } = await openPanel()
  act(() => assistant.hide())
  act(() => void assistant.request(command('1', 'make deploy')))
  await findCard('Agent 想在「Studio」上运行命令')
  await new Promise((resolve) => setTimeout(resolve, 700))
  expect(choice('允许一次')).toBeDisabled()
  act(() => assistant.summon())
  await armed()
  // 收起再出现：重新算。
  act(() => assistant.hide())
  await waitFor(() => expect(choice('允许一次')).toBeDisabled())
  act(() => assistant.summon())
  await waitFor(() => expect(assistant.panel.value.visible).toBe(true))
  expect(choice('允许一次')).toBeDisabled()
  await armed()
})

test('typing goes on: the card takes no focus, and Return approves nothing', async () => {
  const { assistant, user } = await openPanel()
  await user.type(input(), '写到一半')
  act(() => void assistant.request(command('1', 'make deploy', 'using x')))
  await armed()
  expect(input()).toHaveFocus()
  await user.keyboard('{Enter}')
  await waitFor(() => expect(assistant.asked).toEqual(['写到一半']))
  expect(assistant.decisions).toEqual([])
  expect(within(card()).getAllByRole('button').map(({ textContent }) => textContent)).toEqual(['拒绝', '本次对话都允许', '允许一次'])
})

test('one at a time; a later one does not replace what is being read, and waits its own moment', async () => {
  const { assistant, user } = await openPanel()
  act(() => void assistant.request(click('device')))
  await findCard('Amai Agent 想在「Notebook」上点击')
  await armed()
  // Agent 的排在设备的前面。
  act(() => {
    const later = assistant.request(command('agent', 'rm -rf build'))
    const { approvals } = assistant.approvals.value
    assistant.approvals.set({ ...assistant.approvals.value, approvals: [later, ...approvals.filter(({ id }) => id !== later.id)] })
  })
  expect(await screen.findByText('还有 1 项等待批准')).toBeInTheDocument()
  expect(card()).toHaveAccessibleName('Amai Agent 想在「Notebook」上点击')
  expect(choice('拒绝')).toBeEnabled()

  // 用键盘批准：焦点不会落到下一项同一个位置的按钮上，接着按不会批准它。
  choice('允许一次').focus()
  await user.keyboard('{Enter}')
  await findCard('Agent 想在「Studio」上运行命令')
  expect(input()).toHaveFocus()
  expect(choice('允许一次')).toBeDisabled()
  await user.keyboard('{Enter}{Enter}')
  await armed()
  expect(assistant.decisions).toEqual([{ id: 'device', choice: ApprovalChoice.ONCE }])
  await user.click(choice('拒绝'))
  await waitFor(() => expect(assistant.decisions.at(-1)).toEqual({ id: 'agent', choice: ApprovalChoice.DENY }))
})

test('all of a long text can be reached, and it says that there is more', async () => {
  const height = vi.spyOn(Element.prototype, 'scrollHeight', 'get').mockReturnValue(400)
  onTestFinished(() => height.mockRestore())
  const { assistant } = await openPanel()
  act(() => void assistant.request(command('1', `echo ok${'\n'.repeat(40)}rm -rf ~\u{202e}`)))
  await findCard('Agent 想在「Studio」上运行命令')
  const detail = within(card()).getByRole('group', { name: '操作的全部内容' })
  expect(detail.textContent).toBe(`echo ok${'\n'.repeat(40)}rm -rf ~\\u{202e}`)
  expect(detail).toHaveAttribute('tabindex', '0')
  expect(screen.getByText('内容较长，请滚动看完再决定。')).toBeInTheDocument()
})

test('what this version cannot show can only be denied', async () => {
  const { assistant, user } = await openPanel()
  act(() => void assistant.request({ ...click('1'), unknownContent: true }))
  await findCard('Amai Agent 想在「Notebook」上做一件这个版本的 Amai 不认识的事')
  await armed()
  expect(within(card()).getAllByRole('button')).toHaveLength(1)
  await user.click(choice('拒绝'))
  await waitFor(() => expect(assistant.decisions).toEqual([{ id: '1', choice: ApprovalChoice.DENY }]))
})

test('says how long is left', async () => {
  const { assistant } = await openPanel()
  act(() => void assistant.request({ ...command('1', 'ls'), expireTime: timestampFromMs(NOW.getTime() + 75_000) }))
  await findCard('Agent 想在「Studio」上运行命令')
  const timer = within(card()).getByRole('timer')
  expect(timer).toHaveTextContent('1:15')
  vi.setSystemTime(NOW.getTime() + 20_000)
  await waitFor(() => expect(timer).toHaveTextContent('0:55'), { timeout: 2000 })
  vi.setSystemTime(NOW.getTime() + 200_000)
  await waitFor(() => expect(timer).toHaveTextContent('0:00'), { timeout: 2000 })
  // 有没有过期由 Node 说了算：它拿掉之前一直在。
  act(() => assistant.settle('1'))
  await waitFor(() => expect(screen.queryByRole('region')).not.toBeInTheDocument())
})

test('a decision that did not get through says so, and can be made again', async () => {
  const { assistant, user, world } = await openPanel()
  act(() => void assistant.request(command('1', 'ls')))
  await armed()
  world.fail(AssistantService.method.decideApproval, new ConnectError('gone', Code.Unavailable))
  await user.click(choice('允许一次'))
  expect(await screen.findByText('没能把你的决定送到。没有收到决定的操作不会执行。')).toBeInTheDocument()
  expect(choice('拒绝')).toBeEnabled()
})

test('an allowance for a while is listed until it is stopped', async () => {
  const { assistant, user } = await openPanel()
  act(() => void assistant.request(click('1')))
  await armed()
  expect(screen.getByText('「允许 10 分钟」：10 分钟内不再询问：在「Notebook」上点击、滚动与键盘输入')).toBeInTheDocument()
  await user.click(choice('允许 10 分钟'))
  const leases = within(await screen.findByRole('list', { name: '一段时间内允许的操作' }))
  expect(leases.getByText('Amai Agent 可以在「Notebook」上点击与输入')).toBeInTheDocument()
  expect(leases.getByRole('timer')).toHaveTextContent('10:00')
  await user.click(leases.getByRole('button', { name: '停止：Amai Agent 可以在「Notebook」上点击与输入' }))
  await waitFor(() => expect(screen.queryByRole('list', { name: '一段时间内允许的操作' })).not.toBeInTheDocument())
  expect(assistant.stoppedLeases).toMatchObject([{ principal: 'external:mcp:amai-agent', deviceId: 'device-1', capability: DeviceCapability.INPUT }])
})
