/** 一个人的页面上，与他有关的记忆怎么分成几张卡片。只用已有的字段（分类、小节、状态），节内保持传入的顺序（新的在前）。 */
import { MemoryStatus, type MemoryRecord } from '@/gen/amai/v1/records_pb'
import { projects, sections, type MemoryGroup } from '../organizer'

export interface PersonSections {
  /** 社交分类的推荐小节：关系、重要交流、约定，按这个顺序，没有内容的不在里面。 */
  social: readonly MemoryGroup[]
  /** 工作分类的，按项目。 */
  projects: readonly MemoryGroup[]
  /** 其余分类的，以及社交分类里不属于上面几个小节的。 */
  other: readonly MemoryRecord[]
  retired: readonly MemoryRecord[]
}

export function personSections(memories: readonly MemoryRecord[]): PersonSections {
  const active = memories.filter(({ status }) => status === MemoryStatus.ACTIVE)
  const social = sections(
    active.filter(({ category }) => category === 'social'),
    'social',
  ).filter(({ key }) => key !== undefined)
  const placed = new Set(social.flatMap((group) => group.memories))
  return {
    social,
    projects: projects(active.filter(({ category }) => category === 'work')),
    other: active.filter((memory) => memory.category !== 'work' && !placed.has(memory)),
    retired: memories.filter(({ status }) => status === MemoryStatus.RETIRED),
  }
}
