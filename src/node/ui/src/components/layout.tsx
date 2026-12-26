/**
 * 页面的排版：浅灰的底上放白色的卡片，内容居中、宽度有上限，三个页面同宽、同样的边距。
 *
 * 边距按容器宽度变化（打开检查器之后内容区会变窄），用容器查询而不是窗口宽度。
 */
import type { ComponentProps, ReactNode, Ref } from 'react'
import { cn } from '@/lib/utils'

/** 与 macOS 版相同的尺寸，需要按宽度计算排版的地方（网格、分栏）用。 */
export const LAYOUT = {
  /** 阅读栏：一行中文约 45 个字。 */
  readingWidth: 760,
  /** 页面内容的最大宽度。 */
  boardWidth: 900,
  /** 卡片排成两栏所需的最小内容宽度。 */
  twoColumnWidth: 640,
  /** 卡片之间、两栏之间的间距。 */
  cardSpacing: 14,
  padding: 32,
  /** 内容区窄于 `narrowWidth` 时的边距。 */
  narrowPadding: 18,
  narrowWidth: 520,
} as const

export function pagePadding(width: number): number {
  return width < LAYOUT.narrowWidth ? LAYOUT.narrowPadding : LAYOUT.padding
}

const board = 'mx-auto w-full max-w-[964px] px-[18px] @min-[520px]:px-8'

/** 页面的滚动区域。 */
export function PageScroll({ className, contentClassName, children, ref, ...props }: ComponentProps<'div'> & { contentClassName?: string; ref?: Ref<HTMLDivElement> }) {
  return (
    <div ref={ref} className={cn('@container min-h-0 flex-1 overflow-y-auto', className)} {...props}>
      <div className={cn(board, 'pt-4 pb-10', contentClassName)}>{children}</div>
    </div>
  )
}

/** 页面顶部的一条（日期、分类、时间范围）：与下面的内容同宽、同样的边距，不随内容滚动。 */
export function PageBar({ className, children, ...props }: ComponentProps<'div'>) {
  return (
    <div className="@container shrink-0" {...props}>
      <div className={cn(board, 'flex min-w-0 items-center gap-3 pt-3 pb-0.5', className)}>{children}</div>
    </div>
  )
}

/** 一组内容的标题：标题在左，可选的操作在右。 */
export function GroupHeading({ title, detail, children, className }: { title: ReactNode; detail?: ReactNode; children?: ReactNode; className?: string }) {
  return (
    <div className={cn('flex items-baseline gap-2 px-1', className)}>
      <h2 className="text-title3 font-semibold">{title}</h2>
      {detail ? <span className="text-callout text-muted-foreground">{detail}</span> : null}
      {children ? <div className="ml-auto flex items-center gap-2 pl-3">{children}</div> : null}
    </div>
  )
}

/** 小一号的分组标题（小节名）。 */
export function MinorHeading({ children, className }: { children: ReactNode; className?: string }) {
  return <h3 className={cn('px-1 text-sub font-semibold text-muted-foreground', className)}>{children}</h3>
}
