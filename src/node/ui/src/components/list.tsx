/** 列表里的一行、展开行、小标签与"标签：内容"。 */
import { ChevronRight } from 'lucide-react'
import type { ComponentProps, ReactNode } from 'react'
import { cn } from '@/lib/utils'

interface SelectableRowProps extends ComponentProps<'button'> {
  selected: boolean
  /** 卡片里的条目用紧凑的内边距。 */
  compact?: boolean
}

/** 可以点开详情的一行：悬停与选中用同一种浅底色，不加边框。内容可以是任意的行内结构，不能再放按钮。 */
export function SelectableRow({ selected, compact = false, className, ...props }: SelectableRowProps) {
  return (
    <button
      type="button"
      aria-pressed={selected}
      className={cn(
        'block w-full text-left',
        compact ? 'rounded-compact px-2.5 py-[7px]' : 'rounded-row px-3 py-2.5',
        selected ? 'bg-selected' : 'hover:bg-accent',
        className,
      )}
      {...props}
    />
  )
}

/** "显示全部 N 条 / 收起""已撤下 N 条"这样的展开行。 */
export function DisclosureLine({ expanded, className, children, ...props }: ComponentProps<'button'> & { expanded: boolean }) {
  return (
    <button
      type="button"
      aria-expanded={expanded}
      className={cn('flex items-center gap-1.5 rounded-compact px-2.5 py-1.5 text-sub font-medium text-muted-foreground hover:text-foreground', className)}
      {...props}
    >
      <ChevronRight className={cn('icon-12 transition-transform duration-150', expanded && 'rotate-90')} strokeWidth={2.5} aria-hidden />
      {children}
    </button>
  )
}

/** 条目开头的标签与状态这样的小标记：中性的胶囊，不着色。 */
export function TagChip({ className, ...props }: ComponentProps<'span'>) {
  return <span className={cn('inline-block shrink-0 rounded-full bg-secondary px-1.5 py-px text-caption font-medium whitespace-nowrap text-muted-foreground', className)} {...props} />
}

/** 一行"标签：内容"，放在 `FactList` 里。内容自己决定要不要让用户选中（`select-text`）。 */
export function FactRow({ label, children }: { label: ReactNode; children: ReactNode }) {
  return (
    <div className="contents text-callout">
      <dt className="text-muted-foreground">{label}</dt>
      <dd>{children}</dd>
    </div>
  )
}

/** 若干个 `FactRow`。标签一栏按最长的那个定宽：日文的「プライバシーレベル」比别的语言宽，固定的宽度会把它从中间折断。 */
export function FactList({ className, ...props }: ComponentProps<'dl'>) {
  return <dl className={cn('grid grid-cols-[minmax(92px,max-content)_minmax(0,1fr)] items-baseline gap-2', className)} {...props} />
}

/** 关键词的命中处。不区分大小写，`words` 里的每个词都标出来。 */
export function Highlighted({ text, words }: { text: string; words: readonly string[] }) {
  const pattern = words.filter((word) => word !== '').map((word) => word.replace(/[.*+?^${}()|[\]\\]/g, '\\$&'))
  if (pattern.length === 0) return text
  // 带括号的分割把命中的部分留在奇数位上。
  return text.split(new RegExp(`(${pattern.join('|')})`, 'gi')).map((part, index) => (index % 2 === 1 ? <mark key={index}>{part}</mark> : part))
}
