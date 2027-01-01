import { Code, ConnectError } from '@connectrpc/connect'
import { fireEvent, screen, waitFor, within } from '@testing-library/react'
import { beforeEach, expect, test, vi } from 'vitest'
import { ObservationService } from '@/gen/amai/v1/observation_pb'
import { renderWithMock } from '@/test/render'
import type { EraseRequest } from '../frame'
import { MainWindow } from '../main-window'
import EraseDialog from './erase-dialog'

beforeEach(() => {
  vi.spyOn(Element.prototype, 'clientWidth', 'get').mockReturnValue(1100)
  vi.spyOn(Element.prototype, 'clientHeight', 'get').mockReturnValue(20_000)
})

const at = (text: string) => new Date(`2026-12-${text}+09:00`)
const dialog = () => within(screen.getByRole('dialog', { name: '删除屏幕记录' }))
const confirmation = () => within(screen.getByRole('alertdialog', { name: '永久删除这段时间的屏幕记录？' }))
/** 底部的"删除…"：知道会删什么之后才能按。 */
const proceed = () => dialog().getByRole('button', { name: '删除…' })
const record = (id: string) => document.querySelector<HTMLElement>(`[data-record="${id}"]`)

async function openRecord(id: string) {
  const view = await renderWithMock(<MainWindow />)
  await view.user.click(screen.getByRole('radio', { name: '屏幕记录' }))
  await waitFor(() => expect(record(id)).toBeInTheDocument())
  await view.user.click(record(id)!)
  await view.user.click(await within(screen.getByRole('complementary', { name: '详情' })).findByRole('button', { name: '删除…' }))
  await screen.findByRole('dialog')
  return view
}

/** 从自定义范围开始，与活动页、菜单里打开时一样。 */
async function openRange(from: Date, to: Date) {
  const close = vi.fn()
  const request: EraseRequest = { from, to }
  const view = await renderWithMock(<EraseDialog request={request} onClose={close} />)
  return { ...view, close }
}

test('from a record only its own moment is erased, once that has been confirmed', async () => {
  const { user, world } = await openRecord('preview-repeat-4')
  expect(dialog().getByRole('radio', { name: '只删除这一刻' })).toBeChecked()
  expect(await dialog().findByText(/^将删除 2026年12月4日 .* 这一刻的全部屏幕记录，共 1 条。$/)).toBeInTheDocument()

  await user.click(proceed())
  await user.click(confirmation().getByRole('button', { name: '取消' }))
  expect(world.store.observations.has('preview-repeat-4')).toBe(true)

  await user.click(proceed())
  await user.click(confirmation().getByRole('button', { name: '永久删除' }))
  expect(await dialog().findByRole('status')).toHaveTextContent('已删除 1 条屏幕记录')
  await user.click(dialog().getByRole('button', { name: '完成' }))
  expect(screen.queryByRole('dialog')).toBeNull()

  // 页面跟着变更重读：剩下的三次还在，看着的那一条已经没有了。
  await waitFor(() => expect(record('preview-repeat-3')).toHaveTextContent('3 次'))
  expect(record('preview-repeat-4')).toBeNull()
  await waitFor(() => expect(screen.queryByRole('complementary', { name: '详情' })).toBeNull())
})

test('the whole span the content was seen in can be erased at once', async () => {
  const { user, world } = await openRecord('preview-repeat-4')
  await user.click(dialog().getByRole('radio', { name: '这段内容出现的整个时间段（共 4 次）' }))
  expect(await dialog().findByText(/之间的全部屏幕记录，共 4 条。$/)).toBeInTheDocument()
  await user.click(proceed())
  await user.click(confirmation().getByRole('button', { name: '永久删除' }))
  await dialog().findByRole('button', { name: '完成' })
  expect([...world.store.observations.keys()].filter((id) => id.startsWith('preview-repeat'))).toEqual([])
})

test('without a record the flow starts from the last hour', async () => {
  const { user } = await renderWithMock(<MainWindow />)
  await user.click(screen.getByRole('radio', { name: '屏幕记录' }))
  await user.click(await screen.findByRole('button', { name: '更多' }))
  await user.click(screen.getByRole('menuitem', { name: '删除时间段…' }))
  await screen.findByRole('dialog')
  expect(dialog().getAllByRole('radio')).toHaveLength(1)
  expect(dialog().getByLabelText('开始')).toHaveValue('2026-12-04T17:00')
  expect(dialog().getByLabelText('结束')).toHaveValue('2026-12-04T18:00')
})

test('everything derived from the records is named before it goes', async () => {
  await openRange(at('03T00:00:00'), at('03T23:59:59'))
  const removed = await dialog().findByText(/^由这些数据生成、将一并删除的内容（\d+）$/)
  const count = Number(removed.textContent.replace(/\D/g, ''))
  expect(count).toBeGreaterThan(8)
  expect(within(removed.parentElement!).getAllByRole('listitem')).toHaveLength(8)
  expect(within(removed.parentElement!).getByText(`……以及另外 ${count - 8} 项`)).toBeInTheDocument()
  expect(dialog().getByText(/^还有其他来源、会保留的内容（\d+）$/)).toBeInTheDocument()
})

test('nothing can be erased before it is known what would go', async () => {
  const { user, world } = await openRange(at('04T12:00:00'), at('04T13:00:00'))
  await waitFor(() => expect(proceed()).toBeEnabled())

  world.fail(ObservationService.method.previewErase, new ConnectError('', Code.Internal))
  fireEvent.change(dialog().getByLabelText('开始'), { target: { value: '2026-12-04T11:00:00' } })
  expect(await dialog().findByRole('alert')).toHaveTextContent('无法统计这段时间内的屏幕记录')
  expect(proceed()).toBeDisabled()

  world.recover(ObservationService.method.previewErase)
  await user.click(dialog().getByRole('button', { name: '重试' }))
  await waitFor(() => expect(proceed()).toBeEnabled())
})

test('a range has to end after it starts', async () => {
  await openRange(at('04T12:00:00'), at('04T13:00:00'))
  fireEvent.change(dialog().getByLabelText('结束'), { target: { value: '2026-12-04T11:59:59' } })
  expect(dialog().getByText('结束时间必须晚于开始时间')).toBeInTheDocument()
  expect(dialog().getByLabelText('结束')).toBeInvalid()
  expect(proceed()).toBeDisabled()
})

test('an empty range can still be erased: it keeps late data out', async () => {
  const { user, close } = await openRange(at('04T00:10:00'), at('04T00:20:00'))
  expect(await dialog().findByText(/还没有处理完的画面之后也不会写入/)).toBeInTheDocument()
  await user.click(proceed())
  await user.click(confirmation().getByRole('button', { name: '永久删除' }))
  expect(await dialog().findByRole('status')).toHaveTextContent('已经记下这段时间，之后不会再写入。')
  await user.click(dialog().getByRole('button', { name: '完成' }))
  expect(close).toHaveBeenCalledOnce()
})

test('a failed erase is reported and can be tried again', async () => {
  const { user, world, close } = await openRange(at('04T00:00:00'), at('04T23:00:00'))
  const before = world.store.observations.size
  await waitFor(() => expect(proceed()).toBeEnabled())
  world.fail(ObservationService.method.eraseRange, new ConnectError('', Code.Internal))
  await user.click(proceed())
  await user.click(confirmation().getByRole('button', { name: '永久删除' }))
  expect(await dialog().findByRole('alert')).toHaveTextContent('没有删除：出错了，请重试。')
  expect(world.store.observations.size).toBe(before)
  expect(close).not.toHaveBeenCalled()

  world.recover(ObservationService.method.eraseRange)
  await waitFor(() => expect(proceed()).toBeEnabled())
  await user.click(proceed())
  await user.click(confirmation().getByRole('button', { name: '永久删除' }))
  expect(await dialog().findByRole('status')).toHaveTextContent(/^已删除 \d+ 条屏幕记录/)
})
