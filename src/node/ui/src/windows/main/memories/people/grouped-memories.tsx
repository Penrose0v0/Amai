import { MinorHeading } from '@/components/layout'
import { MemoryRow, type MemoryRowOptions } from '../memory-row'
import type { MemoryGroup } from '../organizer'

/** 一张卡片里分成几小组的记忆，每组一个小标题。`untitled` 是不属于任何小节或项目的那一组的标题。 */
export function GroupedMemories({ groups, untitled, ...options }: MemoryRowOptions & { groups: readonly MemoryGroup[]; untitled: string }) {
  return groups.map(({ id, title, memories }) => (
    <section key={id}>
      <MinorHeading className="px-2.5 pt-2 pb-px">{title ?? untitled}</MinorHeading>
      {memories.map((memory) => (
        <MemoryRow key={memory.id} memory={memory} {...options} />
      ))}
    </section>
  ))
}
