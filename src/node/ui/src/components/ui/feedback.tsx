/** 进行中与补充说明：转圈、进度条、悬停提示。 */
import { LoaderCircle } from 'lucide-react'
import { Progress as ProgressPrimitive, Tooltip as TooltipPrimitive } from 'radix-ui'
import type { ComponentProps, ReactNode } from 'react'
import { cn } from '@/lib/utils'

/** 只是图形：旁边要有文字，或在使用处给出 aria-label。 */
export function Spinner({ className, ...props }: ComponentProps<typeof LoaderCircle>) {
  return <LoaderCircle className={cn('icon-14 animate-spin text-current opacity-70', className)} aria-hidden={props['aria-label'] ? undefined : true} {...props} />
}

/** `value` 是 0–100；不知道进度时用 Spinner。 */
export function Progress({ value, className, ...props }: ComponentProps<typeof ProgressPrimitive.Root> & { value: number }) {
  return (
    <ProgressPrimitive.Root value={value} className={cn('h-1.5 w-full overflow-hidden rounded-full bg-secondary', className)} {...props}>
      <ProgressPrimitive.Indicator className="h-full rounded-full bg-primary transition-[width] duration-300" style={{ width: `${value}%` }} />
    </ProgressPrimitive.Root>
  )
}

export const TooltipProvider = TooltipPrimitive.Provider

/**
 * 悬停或聚焦时的补充说明。里面的内容必须能获得焦点（按钮、输入框）：否则用键盘的人看不到。
 * 不要把必须知道的信息只放在这里。
 */
export function Tooltip({ content, children, side = 'bottom' }: { content: ReactNode; children: ReactNode; side?: 'top' | 'bottom' | 'left' | 'right' }) {
  if (!content) return children
  return (
    <TooltipPrimitive.Root>
      <TooltipPrimitive.Trigger
        asChild
        // 菜单、对话框关闭之后，或者切回这个窗口时，焦点是还回来的，之前没有别的控件：不是用户走到了这里，不弹出说明。
        onFocus={(event) => {
          if (!event.relatedTarget) event.preventDefault()
        }}
      >
        {children}
      </TooltipPrimitive.Trigger>
      <TooltipPrimitive.Portal>
        <TooltipPrimitive.Content
          side={side}
          sideOffset={6}
          collisionPadding={8}
          className="z-50 max-w-80 animate-appear rounded-control bg-popover px-2 py-1 text-sub text-foreground shadow-popover"
        >
          {content}
        </TooltipPrimitive.Content>
      </TooltipPrimitive.Portal>
    </TooltipPrimitive.Root>
  )
}
