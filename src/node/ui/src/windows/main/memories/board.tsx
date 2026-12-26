/**
 * 「记忆」页各处共用的界面状态：详情开着的是哪一条、打开哪个人、哪些折叠的内容展开了。
 *
 * 页面在 memories-page.tsx 里提供它；条目、卡片、检查器与 people/ 里的组件从这里取，不层层传递。
 * 只放界面状态：内容一律从查询里读。
 */
import { createContext, use } from 'react'

export interface MemoryBoard {
  /** 右侧详情开着的那条记忆。 */
  selectedId: string | undefined
  /** 打开一条记忆的详情；`undefined` 关闭它。 */
  select: (memoryId: string | undefined) => void
  /** 切到社交分类，打开这个人的页面。 */
  openPerson: (personId: string) => void
  /** 折叠内容按各处自己的键记住有没有展开；换分类时全部收起。 */
  isExpanded: (key: string) => boolean
  toggle: (key: string) => void
}

export const MemoryBoardContext = createContext<MemoryBoard | null>(null)

export function useBoard(): MemoryBoard {
  const board = use(MemoryBoardContext)
  if (!board) throw new Error('useBoard() needs the memories page')
  return board
}
