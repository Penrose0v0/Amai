/** 人物的测试共用的起点：「记忆」页的社交分类。人物与记忆是 src/mock/seed/people.ts 里编的那几个。 */
import { screen, waitFor, within } from '@testing-library/react'
import { expect } from 'vitest'
import type { MockWorld } from '@/mock/world'
import { openMemories, shownRows } from '../test-page'

export { BROKEN, inspector, settled } from '../test-page'

/** `prepare` 在读取社交分类之前改动数据。 */
export async function openSocial(params: Record<string, string> = {}, prepare?: (world: MockWorld) => unknown) {
  const view = await openMemories('社交', params, prepare)
  const { page, user } = view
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
  return { ...view, openPerson }
}

export type SocialPage = Awaited<ReturnType<typeof openSocial>>

/** 正开着的人物页，等到它读出来。 */
export async function personPage(name: string) {
  return within(await screen.findByRole('region', { name }))
}

export const personNamed = ({ store }: MockWorld, name: string) => [...store.people.values()].find((row) => row.displayName === name)!

/** 标题所在的那张卡片。 */
export const cardOf = (heading: HTMLElement) => within(heading.closest('section')!)

/** 页面上看得见的记忆，按先后。 */
export const shownMemories = () => shownRows().map(({ dataset }) => dataset.memoryId!)

export function expectNoDialog() {
  expect(screen.queryByRole('dialog')).toBeNull()
  expect(screen.queryByRole('alertdialog')).toBeNull()
}
