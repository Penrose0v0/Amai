/**
 * 卡片里的一条记忆：正文在左（开头的标签单独排成一枚小标记），右侧是很轻的说明——日期、受保护、不对外开放的等级。
 * 带金额的财务条目，右侧只补上句子里没有写的金额与日期。
 */
import { Lock } from 'lucide-react'
import { SelectableRow, TagChip } from '@/components/list'
import { ContextMenu, ContextMenuContent, ContextMenuItem, ContextMenuTrigger } from '@/components/ui/menu'
import { MemoryStatus, type MemoryRecord } from '@/gen/amai/v1/records_pb'
import { formatMonthDay, parseDay } from '@/lib/format'
import { t } from '@/lib/i18n'
import { cn } from '@/lib/utils'
import { useBoard } from './board'
import { useRevealed } from './board-scroll'
import { levelNote, memoryLocation } from './labels'
import { financeDisplay, leadingTag, listText, memoryDay, sectionName, type Amount, type FinanceDisplay } from './organizer'

/** 除了正文还写出什么：不写日期；日期（右侧）；"分类 · 小节"（正文下面，人物页用）；只有小节（正文下面，搜索结果用）。 */
export type MemoryCaption = 'none' | 'date' | 'location' | 'section'

export interface MemoryRowOptions {
  caption?: MemoryCaption
  /** 一页里最要紧的那一组（当前状态、长期目标）：字大一号。 */
  lead?: boolean
  /** 已完成、已撤下的条目用次要颜色。 */
  dimmed?: boolean
  /** 人物页上的条目：右键菜单里可以解除它与这个人的关联。 */
  onUnlink?: (memory: MemoryRecord) => void
}

export function MemoryRow({ memory, caption = 'date', lead = false, dimmed = false, onUnlink }: MemoryRowOptions & { memory: MemoryRecord }) {
  const { selectedId, select } = useBoard()
  const selected = selectedId === memory.id
  const button = useRevealed<HTMLButtonElement>(selected)
  const finance = financeDisplay(memory)
  const place = caption === 'location' ? memoryLocation(memory) : caption === 'section' ? sectionName(memory) : undefined
  const row = (
    <SelectableRow ref={button} compact selected={selected} data-memory-id={memory.id} className="scroll-my-3" onClick={() => select(selected ? undefined : memory.id)}>
      <span className="flex items-baseline gap-3">
        <span className="flex min-w-0 flex-1 flex-col gap-[3px]">
          <MemoryText memory={memory} finance={finance} lead={lead} dimmed={dimmed} />
          {place ? <span className="truncate text-caption text-faint-foreground">{place}</span> : null}
        </span>
        <RowNote memory={memory} finance={finance} showsDay={caption === 'date'} />
      </span>
    </SelectableRow>
  )
  if (!onUnlink) return row
  return (
    <ContextMenu>
      <ContextMenuTrigger asChild>{row}</ContextMenuTrigger>
      <ContextMenuContent>
        <ContextMenuItem onSelect={() => onUnlink(memory)}>{t('解除关联…')}</ContextMenuItem>
      </ContextMenuContent>
    </ContextMenu>
  )
}

function MemoryText({ memory, finance, lead, dimmed }: { memory: MemoryRecord; finance: FinanceDisplay | undefined; lead: boolean; dimmed: boolean }) {
  const { tag, body } = leadingTag(listText(memory))
  const muted = dimmed || memory.status !== MemoryStatus.ACTIVE
  return (
    <span className="flex items-baseline gap-[7px]">
      {tag ? <TagChip>{tag}</TagChip> : null}
      <span className={cn('line-clamp-8 min-w-0 leading-normal wrap-anywhere whitespace-pre-line', lead ? 'text-title3' : 'text-body', muted && 'text-muted-foreground')}>
        {finance ? <Emphasized finance={finance} className="font-semibold tabular-nums" /> : body}
      </span>
    </span>
  )
}

/** 正文，金额那一处换一种写法：一列条目里仍然一眼找得到金额，句子本身不改。 */
export function Emphasized({ finance: { text, amountRange }, className }: { finance: FinanceDisplay; className: string }) {
  if (!amountRange) return text
  return (
    <>
      {text.slice(0, amountRange[0])}
      <span className={className}>{text.slice(...amountRange)}</span>
      {text.slice(amountRange[1])}
    </>
  )
}

function RowNote({ memory, finance, showsDay }: { memory: MemoryRecord; finance: FinanceDisplay | undefined; showsDay: boolean }) {
  const amount = finance && !finance.amountRange ? amountText(finance.amount) : undefined
  const caption = finance ? financeCaption(memory, finance) : [levelNote(memory.privacyLevel), showsDay ? formatMonthDay(memoryDay(memory)) : ''].filter(Boolean).join(' · ')
  if (!amount && !caption && !memory.userProtected) return null
  return (
    <span className="flex shrink-0 flex-col items-end gap-0.5 whitespace-nowrap tabular-nums">
      {amount ? <span className="font-medium">{amount}</span> : null}
      <RowCaption isProtected={memory.userProtected}>{caption}</RowCaption>
    </span>
  )
}

/** 一条记忆旁边的小字：受保护的标记加上日期与等级。 */
export function RowCaption({ isProtected, children }: { isProtected: boolean; children: string }) {
  if (!isProtected && !children) return null
  return (
    <span className="flex items-baseline gap-[5px] text-caption text-faint-foreground">
      {isProtected ? (
        <span title={t('受你的保护')}>
          <Lock role="img" aria-label={t('受你的保护')} className="inline icon-9 align-baseline" strokeWidth={3} />
        </span>
      ) : null}
      {children}
    </span>
  )
}

export const amountText = ({ amount, currency }: Amount): string => (currency ? `${amount} ${currency}` : amount)

/** 金额旁边的小字：需要标出的等级，以及句子里没有写的日期（"截至 12月5日"）。 */
export function financeCaption(memory: MemoryRecord, { amount, showsDate }: FinanceDisplay): string {
  return [levelNote(memory.privacyLevel), showsDate && amount.date ? amountDate(amount.date, amount.isAsOf) : ''].filter(Boolean).join(' · ')
}

function amountDate(key: string, isAsOf: boolean): string {
  const day = parseDay(key)
  if (!day) return key
  return isAsOf ? t('截至 {0}', formatMonthDay(day)) : formatMonthDay(day)
}
