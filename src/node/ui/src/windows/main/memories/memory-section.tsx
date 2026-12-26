/** 一组记忆的卡片（一个小节、一个项目、搜索结果里的一个分类），以及页面最下面已撤下的记忆。 */
import type { LucideIcon } from 'lucide-react'
import type { ReactNode } from 'react'
import { Card, CardHeader } from '@/components/card'
import { DisclosureLine } from '@/components/list'
import type { MemoryRecord } from '@/gen/amai/v1/records_pb'
import { t } from '@/lib/i18n'
import { useBoard } from './board'
import { MemoryRow, type MemoryRowOptions } from './memory-row'

/** 条目多的一组先只显示前面的一部分，其余的点"显示全部"。 */
export interface Collapse {
  /** 展开状态的键（`MemoryBoard.isExpanded`）。 */
  key: string
  /** 收起时显示的条数。 */
  preview: number
  /** 超过这么多条才收起：为了藏一两条而多一个按钮不值得。 */
  limit: number
}

/** 现在该显示哪几条，以及"显示全部 / 收起"那一行。 */
export function useCollapse(memories: readonly MemoryRecord[], collapse: Collapse | undefined): { shown: readonly MemoryRecord[]; line: ReactNode } {
  const { selectedId, isExpanded, toggle } = useBoard()
  if (!collapse || memories.length <= collapse.limit) return { shown: memories, line: null }
  const { key, preview } = collapse
  // 选中的那一条在收起的部分里时也展开：详情开着，列表里却找不到它，会让人摸不着头脑。
  if (memories.slice(preview).some(({ id }) => id === selectedId)) return { shown: memories, line: null }
  const expanded = isExpanded(key)
  return {
    shown: expanded ? memories : memories.slice(0, preview),
    line: (
      <DisclosureLine expanded={expanded} onClick={() => toggle(key)}>
        {expanded ? t('收起') : t('显示全部 {0} 条', memories.length)}
      </DisclosureLine>
    ),
  }
}

export interface MemorySectionProps extends MemoryRowOptions {
  title: ReactNode
  icon?: LucideIcon
  /** 标题后面很轻的说明：条数、最近的日期。 */
  detail?: ReactNode
  /** 项目这样的"实体"用大一号的标题。 */
  prominent?: boolean
  /** 标题右侧的入口。 */
  action?: ReactNode
  memories: readonly MemoryRecord[]
  collapse?: Collapse
}

export function MemorySection({ title, icon, detail, prominent, action, memories, collapse, ...options }: MemorySectionProps) {
  const { shown, line } = useCollapse(memories, collapse)
  return (
    <Card>
      <CardHeader title={title} icon={icon} detail={detail} prominent={prominent}>
        {action}
      </CardHeader>
      {shown.map((memory) => (
        <MemoryRow key={memory.id} memory={memory} {...options} />
      ))}
      {line}
    </Card>
  )
}

interface RetiredMemoriesProps extends Pick<MemoryRowOptions, 'caption' | 'onUnlink'> {
  /** 按撤下的时间从新到旧。 */
  memories: readonly MemoryRecord[]
  /** 展开状态的键；同一时刻页面上有几处时各用各的。 */
  collapseKey?: string
}

/** 已撤下的记忆：默认收起的一行，展开后是一张卡片。没有时什么都不显示。 */
export function RetiredMemories({ memories, collapseKey = 'retired', ...options }: RetiredMemoriesProps) {
  const { isExpanded, toggle } = useBoard()
  if (memories.length === 0) return null
  const expanded = isExpanded(collapseKey)
  return (
    <div className="flex flex-col items-start gap-1.5 pt-1.5">
      <DisclosureLine expanded={expanded} className="-ml-1.5" onClick={() => toggle(collapseKey)}>
        {t('历史 · 已撤下 {0} 条', memories.length)}
      </DisclosureLine>
      {expanded ? (
        <Card className="w-full">
          {memories.map((memory) => (
            <MemoryRow key={memory.id} memory={memory} dimmed {...options} />
          ))}
        </Card>
      ) : null}
    </div>
  )
}
