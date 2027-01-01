import { RadioGroup } from 'radix-ui'
import type { ReactNode } from 'react'
import { cn } from '@/lib/utils'

interface SegmentedProps<Value extends string> {
  value: Value
  onValueChange: (value: Value) => void
  options: readonly { value: Value; label: ReactNode; title?: string }[]
  'aria-label': string
  /** `toolbar` 是窗口顶栏里的大号胶囊；`content` 用在页面里。 */
  size?: 'toolbar' | 'content'
  className?: string
}

/** 几个互斥的选项并排：切换页面、切换显示方式。左右方向键切换。 */
export function Segmented<Value extends string>({ value, onValueChange, options, size = 'content', className, ...props }: SegmentedProps<Value>) {
  return (
    <RadioGroup.Root
      value={value}
      onValueChange={(next) => onValueChange(next as Value)}
      orientation="horizontal"
      // 用鼠标切换不拿走焦点（WebKit 本来如此，Chromium 会拿）：切到一页之后，方向键归它的内容。
      onMouseDown={(event) => event.preventDefault()}
      className={cn(
        'inline-flex shrink-0 items-center',
        size === 'toolbar' ? 'h-(--toolbar-control) rounded-toolbar border border-card-border bg-card p-[3px]' : 'h-6 rounded-control bg-secondary p-[2px]',
        className,
      )}
      {...props}
    >
      {options.map((option) => (
        <RadioGroup.Item
          key={option.value}
          value={option.value}
          title={option.title}
          className={cn(
            'flex h-full items-center justify-center text-muted-foreground hover:text-foreground data-[state=checked]:text-foreground',
            size === 'toolbar'
              ? 'min-w-[70px] rounded-[calc(var(--radius-toolbar)-3px)] px-3 text-body data-[state=checked]:bg-secondary-hover data-[state=checked]:font-medium'
              : 'rounded-[calc(var(--radius-control)-2px)] px-3 text-callout data-[state=checked]:bg-card data-[state=checked]:shadow-popover',
          )}
        >
          {option.label}
        </RadioGroup.Item>
      ))}
    </RadioGroup.Root>
  )
}
