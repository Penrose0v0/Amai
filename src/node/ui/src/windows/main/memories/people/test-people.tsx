/** 人物的测试共用的起点：主窗口里的「记忆」页，切到社交分类。人物与记忆是 src/mock/seed/people.ts 里编的那几个。 */
import { screen, waitFor, within } from '@testing-library/react'
import { expect } from 'vitest'
import type { MockWorld } from '@/mock/world'
import { renderWithMock } from '@/test/render'
import { MainWindow } from '../../main-window'
// 页面用到时才载入：在这里先载入，这段时间才不会算进第一个测试的等待里。
import '../memories-page'

/** `prepare` 在读取社交分类之前改动数据。 */
export async function openSocial(params: Record<string, string> = {}, prepare?: (world: MockWorld) => Promise<unknown>) {
  const view = await renderWithMock(<MainWindow />, params)
  const { user, world } = view
  await prepare?.(world)
  await user.click(await screen.findByRole('radio', { name: '社交' }))
  const page = within(screen.getByRole('main', { name: '记忆' }))
  const search = async (text: string) => {
    const field = screen.getByRole('searchbox', { name: '搜索人物与记忆' })
    await user.clear(field)
    await user.type(field, `${text}{Enter}`)
  }
  /** 点开写着这些文字的那张名片：同名的人靠名片上的其他文字分清。 */
  const openPerson = async (text: RegExp, name: string) => {
    const card = await waitFor(() => {
      const [found, ...others] = page.getAllByRole('listitem').filter((item) => text.test(item.textContent))
      expect(others).toEqual([])
      return within(found!)
    })
    await user.click(card.getByRole('button'))
    return personPage(name)
  }
  return { ...view, page, search, openPerson }
}

export type SocialPage = Awaited<ReturnType<typeof openSocial>>

/** 正开着的人物页，等到它读出来。 */
export async function personPage(name: string) {
  return within(await screen.findByRole('region', { name }))
}

export const personNamed = ({ store }: MockWorld, name: string) => [...store.people.values()].find((row) => row.displayName === name)!

/** 标题所在的那张卡片。 */
export const cardOf = (heading: HTMLElement) => within(heading.closest('section')!)

/** 页面上看得见的记忆，按先后。盖在人物页下面的列表不算。 */
export const shownMemories = () => screen.queryAllByRole('button').flatMap(({ dataset }) => dataset.memoryId ?? [])

/** 右侧的详情；没有开着时会失败。 */
export const inspector = () => within(screen.getByRole('complementary', { name: '详情' }))

export async function openMemory({ user, page }: Pick<SocialPage, 'user' | 'page'>, text: RegExp) {
  await user.click(await page.findByRole('button', { name: text }))
  await inspector().findByRole('heading', { name: '相关人物' })
}

/** 写入之后，变更通知要过一会儿才让页面重读。 */
export const settled = (check: () => void) => waitFor(check, { timeout: 3000 })

export function expectNoDialog() {
  expect(screen.queryByRole('dialog')).toBeNull()
  expect(screen.queryByRole('alertdialog')).toBeNull()
}
