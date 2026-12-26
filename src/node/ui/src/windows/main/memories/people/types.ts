/**
 * 人物部分与「记忆」页之间的接口。页面负责分类、搜索、详情与笔记；人物的列表、档案、关联与合并都在这个目录里。
 *
 * 选中一条记忆、打开另一个人、折叠状态从 `useBoard()` 取（../board.tsx）。跳到证据用 `useMainWindow().open`。
 * 人物页与列表里的记忆用 `MemoryRow` / `MemorySection`（../memory-row.tsx、../memory-section.tsx）：它们带着方向键要用的标记，
 * 自己另写一种行的话方向键走不到。
 */
import type { PersonOverview } from '@/gen/amai/v1/people_pb'
import type { MemoryRecord, PersonRecord } from '@/gen/amai/v1/records_pb'

/** 社交分类的内容：人物名片，以及"待整理"（合并建议、还没有关联到人物的记忆）。笔记在它上面、已撤下的记忆在它下面，由页面显示。 */
export interface PeopleSectionProps {
  /** 全部人物，最近有动静的在前。可以是空的：那时页面上还有社交记忆或笔记。 */
  people: readonly PersonOverview[]
  /** 全部有效的社交记忆，按小节与小节内的顺序：没有关联到任何人的要从中分出来，一条都不能少。 */
  memories: readonly MemoryRecord[]
}

/**
 * 一个人的页面。它盖住列表、占满页面的内容区（右侧留给记忆的详情），所以自己带滚动区域与"‹ 人物"返回条。
 * 换一个人时会重新挂载；Esc 由页面处理。这个人已经不在时由它说明。
 */
export interface PersonInspectorProps {
  personId: string
  /** 回到人物列表：返回条、删除之后。并入另一个人之后用 `useBoard().openPerson` 打开保留下来的那一个。 */
  onClose: () => void
}

/** 记忆详情里的"相关人物"一节：列出、关联、解除，或新建一个人并关联。 */
export interface RelatedPeopleProps {
  memory: MemoryRecord
}

/** 搜索结果里的人物，排在记忆前面。由页面查询：有没有结果要两边一起算。 */
export interface PeopleSearchResultsProps {
  people: readonly PersonRecord[]
}

/** 从顶栏或空状态新建一个人。挂载时就是打开的；`createdId` 有值时页面会打开那个人。 */
export interface NewPersonDialogProps {
  onClose: (createdId?: string) => void
}
