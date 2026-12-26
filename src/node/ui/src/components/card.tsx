/** 卡片：一组内容（一个小节、一个人、一天的活动）。不嵌套、不加阴影，卡片里的条目靠留白分开。 */
import type { LucideIcon } from 'lucide-react'
import type { ComponentProps, ReactNode } from 'react'
import { cn } from '@/lib/utils'
import { LAYOUT } from './layout'

/** 里面的条目自带内边距，所以卡片自己的很小；直接放文字时用 `className="p-4"`。 */
export function Card({ className, ...props }: ComponentProps<'section'>) {
  return <section className={cn('rounded-card border border-card-border bg-card p-1.5', className)} {...props} />
}

interface CardHeaderProps {
  title: ReactNode
  icon?: LucideIcon
  /** 一句很轻的说明：条数、日期。 */
  detail?: ReactNode
  /** 项目、人物这样的"实体"用大一号的标题。 */
  prominent?: boolean
  /** 右侧的操作。 */
  children?: ReactNode
}

export function CardHeader({ title, icon: Icon, detail, prominent = false, children }: CardHeaderProps) {
  return (
    <header className="flex items-baseline gap-[7px] px-2.5 pt-[9px] pb-[5px]">
      {Icon ? <Icon className="relative top-[2px] icon-14 text-muted-foreground" aria-hidden /> : null}
      <h2 className={cn('line-clamp-2 min-w-0', prominent ? 'text-title3 font-semibold' : 'text-headline')}>{title}</h2>
      {detail ? <span className="shrink-0 text-caption text-faint-foreground">{detail}</span> : null}
      {children ? <div className="ml-auto flex shrink-0 items-center gap-1 pl-2">{children}</div> : null}
    </header>
  )
}

/**
 * 宽度够时排成两栏：按顺序把每一组放进当时较矮的那一栏，大体保持原来的先后，两栏高度也不会差太多。
 * 高度是估的（`weight`），不需要先排一遍版。`width` 是内容区去掉边距之后的宽度。
 */
export function CardColumns<Item>({
  items,
  width,
  weight,
  children,
  itemKey,
}: {
  items: readonly Item[]
  width: number
  weight: (item: Item) => number
  itemKey: (item: Item) => string
  children: (item: Item) => ReactNode
}) {
  const columns = width >= LAYOUT.twoColumnWidth && items.length > 1 ? splitColumns(items, weight) : [items]
  return (
    <div className="flex items-start gap-3.5">
      {columns.map((column, index) => (
        <div key={index} className="flex min-w-0 flex-1 flex-col gap-3.5">
          {column.map((item) => (
            <div key={itemKey(item)}>{children(item)}</div>
          ))}
        </div>
      ))}
    </div>
  )
}

export function splitColumns<Item>(items: readonly Item[], weight: (item: Item) => number): [Item[], Item[]] {
  const left: Item[] = []
  const right: Item[] = []
  let leftHeight = 0
  let rightHeight = 0
  for (const item of items) {
    if (leftHeight <= rightHeight) {
      left.push(item)
      leftHeight += weight(item)
    } else {
      right.push(item)
      rightHeight += weight(item)
    }
  }
  return [left, right]
}
