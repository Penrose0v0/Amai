/** 「记忆」页的测试共用的起点：主窗口打开时就在这一页。记忆是 src/mock/seed/memories.ts 里编的那些。 */
import { Code, ConnectError } from '@connectrpc/connect'
import { screen, waitFor, within } from '@testing-library/react'
import type { MockWorld } from '@/mock/world'
import type { MemoryRow } from '@/mock/store'
import { renderWithMock } from '@/test/render'
import { MainWindow } from '../main-window'
// 页面用到时才载入：在这里先载入，这段时间才不会算进第一个测试的等待里。
import './memories-page'

/** `category` 是界面上的名称。`prepare` 在读取那个分类之前改动数据，对打开窗口就会读的综合没有用。 */
export async function openMemories(category = '综合', params: Record<string, string> = {}, prepare?: (world: MockWorld) => unknown) {
  const view = await renderWithMock(<MainWindow />, params)
  const { user, world } = view
  await prepare?.(world)
  const page = within(await screen.findByRole('main', { name: '记忆' }))
  // 标题栏里的按钮由页面放上去：有了它，页面才算载入。
  await screen.findByRole('button', { name: '更多' })
  const show = async (name: string) => user.click(await page.findByRole('radio', { name }))
  if (category !== '综合') await show(category)
  const search = async (text: string) => {
    const field = screen.getByRole('searchbox', { name: '搜索人物与记忆' })
    await user.clear(field)
    await user.type(field, `${text}{Enter}`)
  }
  /** 点开一条记忆，等详情读完。 */
  const openMemory = async (text: RegExp) => {
    await user.click(await page.findByRole('button', { name: text }))
    await inspector().findByRole('heading', { name: '证据' })
  }
  const menu = async (button: string, item: string) => {
    await user.click(screen.getByRole('button', { name: button }))
    await user.click(await screen.findByRole('menuitem', { name: item }))
  }
  return { ...view, page, show, search, openMemory, menu }
}

/** Hub 自己出了错。给界面看的话里不能带上它的说明。 */
export const BROKEN = new ConnectError('disk I/O error', Code.Internal)

/** 右侧的详情；没有开着时会失败。 */
export const inspector = () => within(screen.getByRole('complementary', { name: '详情' }))
export const inspectorIsOpen = () => screen.queryByRole('complementary', { name: '详情' }) !== null

/** 页面上看得见的标题，按先后。 */
export const headings = () => within(screen.getByRole('main')).queryAllByRole('heading').map(({ textContent }) => textContent)

/** 标题所在的那张卡片。 */
export const card = (title: string) => within(screen.getByRole('heading', { name: title }).closest('section')!)

/** 看得见的记忆，按页面上的先后。盖在人物页下面的列表不算。 */
export const shownRows = (area: Pick<typeof screen, 'queryAllByRole'> = screen) => area.queryAllByRole('button').filter(({ dataset }) => dataset.memoryId !== undefined)
export const shownTexts = (area?: Pick<typeof screen, 'queryAllByRole'>) => shownRows(area).map(({ textContent }) => textContent)

/** 写入之后，变更通知要过一会儿才让页面重读。 */
export const settled = (check: () => void) => waitFor(check, { timeout: 3000 })

/** 模拟 Hub 里文字以此开头的那条记忆。 */
export function stored(world: MockWorld, text: string): MemoryRow {
  const found = [...world.store.memories.values()].find((memory) => memory.text.startsWith(text))
  if (!found) throw new Error(`no memory starts with ${text}`)
  return found
}
