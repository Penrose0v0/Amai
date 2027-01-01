/**
 * 各个分类的排版。每个分类按内容的性质组织成卡片，不是同一种列表换个标题：综合是个人信息页，工作按项目，目标按"现在要做的 /
 * 已经定下的 / 做完的"，健康按小节带日期，财务把余额与流水分开。分组见 organizer.ts。社交按人物，在 people/ 里。
 */
import { ChevronRight, PencilLine, type LucideIcon } from 'lucide-react'
import type { ReactNode } from 'react'
import { Card, CardColumns } from '@/components/card'
import { MinorHeading } from '@/components/layout'
import { Markdown } from '@/components/markdown'
import { Button } from '@/components/ui/button'
import { Tooltip } from '@/components/ui/feedback'
import type { NoteRecord } from '@/gen/amai/v1/note_pb'
import type { MemoryRecord } from '@/gen/amai/v1/records_pb'
import { formatMonthDay } from '@/lib/format'
import { t } from '@/lib/i18n'
import { categoryName } from '@/lib/memory-categories'
import { cn } from '@/lib/utils'
import { useMainWindow } from '../frame'
import { useBoard } from './board'
import { useRevealed } from './board-scroll'
import { categoryIcon, memoryCount } from './labels'
import { Emphasized, RowCaption, financeCaption, type MemoryRowOptions } from './memory-row'
import { MemorySection } from './memory-section'
import { balances, financeDisplay, lastChanged, overviewTarget, projects, searchGroups, sectionIcon, sections, weight, type FinanceDisplay, type MemoryGroup } from './organizer'

const SECTION_COLLAPSE = { preview: 8, limit: 10 }
/** 工作页先看到的是"有哪些项目、各自最近怎样"，不是所有项目的所有条目。 */
const PROJECT_COLLAPSE = { preview: 3, limit: 4 }

interface CategoryLayoutProps {
  category: string
  memories: readonly MemoryRecord[]
  /** 内容区去掉边距之后的宽度：决定卡片排成一栏还是两栏。 */
  width: number
}

export function CategoryLayout({ category, memories, width }: CategoryLayoutProps) {
  switch (category) {
    case 'general':
      return <GeneralLayout groups={sections(memories, category)} width={width} />
    case 'work':
      return <WorkLayout memories={memories} />
    case 'goals':
      return <GoalsLayout groups={sections(memories, category)} width={width} />
    case 'finance':
      return <FinanceLayout groups={sections(memories, category)} />
    default:
      return <Columns groups={sections(memories, category)} width={width}>{(group) => <GroupCard category={category} group={group} />}</Columns>
  }
}

interface GroupCardProps extends MemoryRowOptions {
  category: string
  group: MemoryGroup
  action?: ReactNode
}

/** 一个小节的卡片。条目很多时先只显示前面的一部分。 */
function GroupCard({ category, group, ...options }: GroupCardProps) {
  return (
    <MemorySection
      title={group.title ?? t('其他')}
      icon={sectionIcon(category, group.key)}
      memories={group.memories}
      collapse={{ key: `section:${group.id}`, ...SECTION_COLLAPSE }}
      {...options}
    />
  )
}

function Columns({ groups, width, children }: { groups: readonly MemoryGroup[]; width: number; children: (group: MemoryGroup) => ReactNode }) {
  if (groups.length === 0) return null
  return (
    <CardColumns
      items={groups}
      width={width}
      itemKey={(group) => group.id}
      // 分栏时估高度只算收起时看得见的那几条。
      weight={({ memories }) => weight(memories.length > SECTION_COLLAPSE.limit ? memories.slice(0, SECTION_COLLAPSE.preview) : memories)}
    >
      {children}
    </CardColumns>
  )
}

/** "当前状态"是这一页的开头。不写日期：这些信息相对稳定，每条都标一个日期只会像一张表；日期在详情里。 */
function GeneralLayout({ groups, width }: { groups: readonly MemoryGroup[]; width: number }) {
  const status = groups.find(({ key }) => key === 'status')
  return (
    <>
      {status ? <MemorySection title={status.title} icon={sectionIcon('general', status.key)} memories={status.memories} caption="none" lead /> : null}
      <Columns groups={groups.filter((group) => group !== status)} width={width}>
        {(group) => <GroupCard category="general" group={group} caption="none" action={<CategoryLink section={group.key} />} />}
      </Columns>
    </>
  )
}

/** "工作概况"这样的小节是对另一个分类的概括：给一个去那个分类的入口。 */
function CategoryLink({ section }: { section: string | undefined }) {
  const { open } = useMainWindow()
  const target = overviewTarget(section)
  if (!target) return null
  return (
    <Tooltip content={t('打开这个分类')}>
      <Button variant="link" size="inline" className="gap-0.5 text-caption text-muted-foreground" onClick={() => open('memories', { category: target })}>
        {categoryName(target)}
        <ChevronRight className="icon-11" strokeWidth={2.5} aria-hidden />
      </Button>
    </Tooltip>
  )
}

function WorkLayout({ memories }: { memories: readonly MemoryRecord[] }) {
  return projects(memories).map((project) => (
    <MemorySection
      key={project.id}
      title={project.title ?? t('未归入项目')}
      detail={[memoryCount(project.memories.length), t('最近更新于 {0}', formatMonthDay(lastChanged(project.memories[0]!)))].join(' · ')}
      prominent
      memories={project.memories}
      collapse={{ key: `project:${project.id}`, ...PROJECT_COLLAPSE }}
    />
  ))
}

/** 不显示完成百分比：数据里没有，也不去推断。 */
function GoalsLayout({ groups, width }: { groups: readonly MemoryGroup[]; width: number }) {
  const longTerm = groups.find(({ key }) => key === 'long-term')
  const done = groups.find(({ key }) => key === 'done')
  return (
    <>
      {longTerm ? <GroupCard category="goals" group={longTerm} lead /> : null}
      <Columns groups={groups.filter((group) => group !== longTerm && group !== done)} width={width}>
        {(group) => <GroupCard category="goals" group={group} />}
      </Columns>
      {done ? <GroupCard category="goals" group={done} dimmed /> : null}
    </>
  )
}

/** 先是"现在有多少"，再按小节是一笔一笔的记录。不做合计：币种与口径可能不同，加起来的数字没有依据。 */
function FinanceLayout({ groups }: { groups: readonly MemoryGroup[] }) {
  const parts = groups.map((group) => ({ group, ...balances(group.memories) }))
  const tiles = parts.flatMap(({ group, balances: held }) => held.map((memory) => ({ group, memory })))
  return (
    <>
      {tiles.length > 0 ? (
        <div className="grid grid-cols-[repeat(auto-fill,minmax(230px,1fr))] gap-3.5">
          {tiles.map(({ group, memory }) => (
            <BalanceTile key={memory.id} memory={memory} label={group.title ?? t('其他')} icon={sectionIcon('finance', group.key)} />
          ))}
        </div>
      ) : null}
      {parts.map(({ group, entries }) => (entries.length > 0 ? <GroupCard key={group.id} category="finance" group={{ ...group, memories: entries }} /> : null))}
    </>
  )
}

/** 一个"现在有多少"的数字，自成一张卡片：属于哪个小节、数字、说的是什么、截至哪一天。 */
function BalanceTile({ memory, label, icon: Icon }: { memory: MemoryRecord; label: string; icon: LucideIcon | undefined }) {
  const { selectedId, select } = useBoard()
  const selected = selectedId === memory.id
  const button = useRevealed<HTMLButtonElement>(selected)
  const finance = financeDisplay(memory)
  return (
    <button
      ref={button}
      type="button"
      aria-pressed={selected}
      data-memory-id={memory.id}
      className={cn('flex min-h-28 min-w-0 scroll-my-3 flex-col gap-2 rounded-card border bg-card p-4 text-left', selected ? 'border-selected-border bg-linear-0 from-selected to-selected' : 'border-card-border hover:border-input')}
      onClick={() => select(selected ? undefined : memory.id)}
    >
      <span className="flex items-center gap-1.5 text-sub font-semibold text-muted-foreground">
        {Icon ? <Icon className="icon-12" strokeWidth={2.25} aria-hidden /> : null}
        {label}
      </span>
      {finance ? <Statement finance={finance} /> : null}
      <span className="mt-auto">
        <RowCaption isProtected={memory.userProtected}>{finance ? financeCaption(memory, finance) : ''}</RowCaption>
      </span>
    </button>
  )
}

const figure = 'text-[24px] leading-7 font-semibold text-foreground tabular-nums'

/** 句子里写着金额时，卡片就是这句话，金额那一处放大；没有写时，数字单独一行，下面是这句话。 */
function Statement({ finance }: { finance: FinanceDisplay }) {
  if (finance.amountRange) {
    return (
      <span className="line-clamp-3 text-callout wrap-anywhere text-muted-foreground">
        <Emphasized finance={finance} className={figure} />
      </span>
    )
  }
  const { amount, currency } = finance.amount
  return (
    <>
      <span className="truncate text-callout font-medium text-muted-foreground">
        <span className={figure}>{amount}</span>
        {currency ? ` ${currency}` : null}
      </span>
      <span className="line-clamp-2 text-callout wrap-anywhere text-muted-foreground">{finance.text}</span>
    </>
  )
}

/** 搜索到的记忆：一个分类一张卡片，当前分类在最前；卡片里按相关度，每条标出所在的小节。 */
export function SearchLayout({ memories, current }: { memories: readonly MemoryRecord[]; current: string }) {
  if (memories.length === 0) return null
  return (
    <div className="flex flex-col gap-2.5">
      <MinorHeading>{memories.length === 1 ? t('找到 1 条记忆') : t('找到 {0} 条记忆', memories.length)}</MinorHeading>
      <div className="flex flex-col gap-3.5">
        {searchGroups(memories, current).map((group) => (
          <MemorySection
            key={group.category}
            title={categoryName(group.category)}
            icon={categoryIcon(group.category)}
            detail={memoryCount(group.memories.length)}
            memories={group.memories}
            caption="section"
          />
        ))}
      </div>
    </div>
  )
}

/** 这个分类里你自己写下的笔记。原样显示，Amai 不会改动。 */
export function NotesCard({ notes }: { notes: readonly NoteRecord[] }) {
  if (notes.length === 0) return null
  return (
    <Card className="flex flex-col gap-2.5 p-4">
      <h2 className="flex items-center gap-1.5 text-sub font-semibold text-muted-foreground">
        <PencilLine className="icon-13" aria-hidden />
        {t('我的笔记')}
      </h2>
      {notes.map(({ id, body }) => (
        <Markdown key={id}>{body.trim()}</Markdown>
      ))}
    </Card>
  )
}
