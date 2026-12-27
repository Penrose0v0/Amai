import { Code, ConnectError } from '@connectrpc/connect'
import { screen, waitFor, within } from '@testing-library/react'
import { describe, expect, test } from 'vitest'
import { NodeService } from '@/gen/amai/node/v1/node_pb'
import { renderWithMock } from '@/test/render'
import { restoreProgress, saveProgress } from '@/windows/onboarding/progress'
import { section } from '../shared/testing'
import AdvancedPage from './advanced'

describe('files', () => {
  test('each folder opens in the file manager', async () => {
    const { user, world } = await renderWithMock(<AdvancedPage />)
    for (const name of ['Markdown 导出', '数据文件夹', '配置文件']) await user.click(screen.getByRole('button', { name: `在访达中显示: ${name}` }))
    await waitFor(() => expect(world.opened).toEqual(['folder:MEMORY', 'folder:DATA', 'folder:CONFIG']))
    expect(screen.getByText('主数据库、屏幕记录的图像、原始缓冲与升级前的备份都在这里。')).toBeInTheDocument()
  })

  test('a device that uses a hub elsewhere has no export, and other data in its folder', async () => {
    await renderWithMock(<AdvancedPage />, { remote: '1' })
    expect(await screen.findByText('原始缓冲、还没上传的记录，以及这台 Mac 以前自己的数据都在这里。')).toBeInTheDocument()
    expect(screen.queryByText('Markdown 导出')).not.toBeInTheDocument()
  })

  test('a folder that cannot be opened is reported', async () => {
    const { user, world } = await renderWithMock(<AdvancedPage />)
    world.fail(NodeService.method.revealFolder, new ConnectError('no', Code.Internal))
    await user.click(screen.getByRole('button', { name: '在访达中显示: 数据文件夹' }))
    expect(await within(section('文件')).findByRole('alert')).toHaveTextContent('出错了，请重试。')
  })
})

describe('data left behind by an upgrade', () => {
  const name = '升级前的数据'

  test('is deleted only after a confirmation', async () => {
    const { user, world } = await renderWithMock(<AdvancedPage />)
    const leftovers = within(await screen.findByRole('region', { name }))
    expect(leftovers.getByText('1.29 GB')).toBeInTheDocument()
    await user.click(leftovers.getByRole('button', { name: '在访达中显示: 旧版数据与备份' }))
    await waitFor(() => expect(world.opened).toEqual(['leftovers']))

    await user.click(leftovers.getByRole('button', { name: '删除…' }))
    const question = within(await screen.findByRole('alertdialog', { name: '删除升级前的旧版数据与备份？' }))
    await user.click(question.getByRole('button', { name: '取消' }))
    await waitFor(() => expect(screen.queryByRole('alertdialog')).not.toBeInTheDocument())
    expect(leftovers.getByText('1.29 GB')).toBeInTheDocument()
    expect(leftovers.getByRole('button', { name: '删除…' })).toHaveFocus()

    await user.keyboard('{Enter}')
    await user.click(within(await screen.findByRole('alertdialog')).getByRole('button', { name: '删除' }))
    expect(await leftovers.findByText('已删除。')).toBeInTheDocument()
    expect(leftovers.getByText('没有')).toBeInTheDocument()
    expect(leftovers.queryByRole('button', { name: '删除…' })).not.toBeInTheDocument()
  })

  test('says how many could not be deleted, and they can be tried again', async () => {
    const { user, world } = await renderWithMock(<AdvancedPage />)
    const remove = async () => {
      await user.click(await screen.findByRole('button', { name: '删除…' }))
      await user.click(within(await screen.findByRole('alertdialog')).getByRole('button', { name: '删除' }))
    }
    world.lockedLeftovers.add('extracted').add('backup')
    await remove()
    expect(await screen.findByText('有 2 项没能删除，可以在访达中手动处理。')).toBeInTheDocument()
    world.lockedLeftovers.delete('backup')
    await remove()
    expect(await screen.findByText('有一项没能删除，可以在访达中手动处理。')).toBeInTheDocument()
    expect(within(section(name)).getByText('48.3 MB')).toBeInTheDocument()
  })

  test('a failed request stays in the dialog', async () => {
    const { user, world } = await renderWithMock(<AdvancedPage />)
    world.fail(NodeService.method.removeLeftovers, new ConnectError('no', Code.Internal))
    await user.click(await screen.findByRole('button', { name: '删除…' }))
    const question = within(await screen.findByRole('alertdialog'))
    await user.click(question.getByRole('button', { name: '删除' }))
    expect(await question.findByRole('alert')).toHaveTextContent('出错了，请重试。')
    world.recover(NodeService.method.removeLeftovers)
    await user.click(question.getByRole('button', { name: '删除' }))
    expect(await screen.findByText('已删除。')).toBeInTheDocument()
  })

  test('is not mentioned when there is none', async () => {
    const { client } = await renderWithMock(<AdvancedPage />, { scale: 'empty' })
    await waitFor(() => expect(client.isFetching()).toBe(0))
    expect(screen.queryByRole('region', { name })).not.toBeInTheDocument()
  })
})

test('relaunches, and shows the introduction again from its first step', async () => {
  const { user, world } = await renderWithMock(<AdvancedPage />)
  saveProgress({ step: 'done', memoryModel: 'applied' })
  await user.click(screen.getByRole('button', { name: '重新启动' }))
  await waitFor(() => expect(world.opened).toEqual(['relaunch']))
  await user.click(screen.getByRole('button', { name: '重新显示' }))
  await waitFor(() => expect(world.opened).toEqual(['relaunch', 'onboarding']))
  expect(restoreProgress().step).toBe('welcome')
})
