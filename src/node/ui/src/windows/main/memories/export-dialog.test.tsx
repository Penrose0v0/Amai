import { screen, waitFor, within } from '@testing-library/react'
import { expect, test } from 'vitest'
import { ExportConflictReason } from '@/gen/amai/node/v1/export_pb'
import { inspectorIsOpen, openMemories } from './test-page'

type Page = Awaited<ReturnType<typeof openMemories>>

const start = ({ menu }: Page, format: 'Markdown' | 'JSON') => menu('更多', `导出为 ${format}…`)
/** 写完、或没有写成时的对话框。 */
const result = async (title: string) => within(await screen.findByRole('dialog', { name: title }))
const close = async ({ user }: Page) => {
  await user.click(screen.getByRole('button', { name: '完成' }))
  await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull())
}

test('Markdown goes to the chosen folder, and the dialog says what was written and where', async () => {
  const view = await openMemories()
  await start(view, 'Markdown')
  const dialog = await result('正在导出…')
  // 正在写的时候关不掉。
  expect(dialog.getByRole('button', { name: '完成' })).toBeDisabled()
  await view.user.keyboard('{Escape}')
  const done = await result('已导出为 Markdown')
  const { memories, activities, notes } = view.world.store
  expect(done.getByText(`${memories.size} 条记忆、${activities.size} 条活动、${notes.size} 条笔记`)).toBeVisible()
  expect(done.getByText('/Users/demo/Documents/Amai export')).toBeVisible()
  expect(done.getByText('新写入或更新 9 个文件，0 个文件内容没有变化。')).toBeVisible()
  expect(done.getByRole('button', { name: '完成' })).toHaveFocus()
  await view.user.click(done.getByRole('button', { name: '在访达中显示' }))
  await waitFor(() => expect(view.world.exports.revealed).toEqual(['']))
  await close(view)
  expect(screen.getByRole('button', { name: '更多' })).toHaveFocus()
})

test('files that were changed elsewhere are listed, and replaced only when the user agrees', async () => {
  const view = await openMemories()
  const { exports } = view.world
  exports.conflicts = [
    { path: 'work.md', reason: ExportConflictReason.MODIFIED },
    { path: 'daily/2026-12-03.md', reason: ExportConflictReason.NOT_CREATED_BY_EXPORT },
    { path: 'health.md', reason: ExportConflictReason.UNREADABLE },
  ]
  exports.suppressed = ['general.md']
  await start(view, 'Markdown')
  let done = await result('已导出为 Markdown')
  expect(done.getByText('有 3 个文件没有覆盖：')).toBeVisible()
  expect(done.getAllByRole('listitem').map(({ textContent }) => textContent)).toEqual([
    'work.md上次导出之后，这个文件在别处被修改过。',
    'daily/2026-12-03.md那里已经有一个不是由导出生成的同名文件。',
    'health.md那里的文件读不出来。',
  ])
  expect(done.getByText(/^有 1 个文件只写了你的手写内容/)).toBeVisible()
  // 先比较两个版本：这次要写的内容在 .conflicts 里。
  await view.user.click(done.getAllByRole('button', { name: '在访达中显示' })[1]!)
  await waitFor(() => expect(exports.revealed).toEqual(['.conflicts/work.md']))
  expect(exports.conflicts).toHaveLength(3)

  await view.user.click(done.getByRole('button', { name: '替换这些文件（先另存原来的版本）' }))
  await result('正在导出…')
  done = await result('已导出为 Markdown')
  expect(done.getByText('已替换 2 个文件，原来的版本另存在：')).toBeVisible()
  expect(done.getByText(/^work\.md → \.conflicts\/work\.user-/)).toBeVisible()
  // 读不出来的没有办法先另存，仍然不替换，也不再提供替换。
  expect(done.getAllByRole('listitem').map(({ textContent }) => textContent)).toEqual(['health.md那里的文件读不出来。'])
  expect(done.queryByRole('button', { name: /^替换这些文件/ })).toBeNull()
})

test('JSON is one file', async () => {
  const view = await openMemories()
  await start(view, 'JSON')
  const done = await result('已导出为 JSON')
  expect(done.getByText('/Users/demo/Documents/Amai export/amai-memory-20261204-180000.json')).toBeVisible()
  expect(done.getByText('文件里有每一条的隐私等级与来源标识，不含屏幕记录的原文。')).toBeVisible()
  await view.user.click(done.getByRole('button', { name: '在访达中显示' }))
  await waitFor(() => expect(view.world.exports.revealed).toEqual(['amai-memory-20261204-180000.json']))
})

test('changing one’s mind in the folder chooser leaves nothing behind, and another export can start', async () => {
  const view = await openMemories()
  const { exports } = view.world
  exports.choice = 'cancel'
  await start(view, 'Markdown')
  await new Promise((resolve) => setTimeout(resolve, 200))
  expect(screen.queryByRole('dialog')).toBeNull()
  exports.choice = 'folder'
  await start(view, 'JSON')
  await result('已导出为 JSON')
})

test('the folder of the automatic export is refused', async () => {
  const view = await openMemories()
  view.world.exports.choice = 'reserved'
  await start(view, 'Markdown')
  const failed = await result('导出没有完成')
  expect(failed.getByRole('alert')).toHaveTextContent('不能导出到 Amai 正在使用的记忆目录，请选择其他文件夹。')
  await close(view)
})

test('a file that cannot be written, and a hub that cannot be reached, are explained without internal details', async () => {
  const view = await openMemories()
  const { world } = view
  world.exports.failing = true
  await start(view, 'JSON')
  expect((await result('导出没有完成')).getByRole('alert')).toHaveTextContent(/^文件没有写成。请确认文件夹还在、磁盘没有满，并且 Amai 有写入的权限。$/)
  await close(view)

  // 选文件夹、写文件是 Node 的事，内容要从 Hub 读。
  world.exports.failing = false
  world.setReachable(false)
  await start(view, 'JSON')
  expect((await result('导出没有完成')).getByRole('alert')).toHaveTextContent('暂时连不上 Amai Hub，连上之后会自动恢复。')
  await close(view)
  expect(inspectorIsOpen()).toBe(false)
})
