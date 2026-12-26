/**
 * 设置页的分组表单：一组一个浅色的框，左边是名称、右边是控件，组的下面可以有一段说明。
 * 引导、加入 Hub 的窗口里需要填写的部分也用它。
 */
import { useId, type ComponentProps, type ReactNode } from 'react'
import { scrollableByKeyboard } from '@/lib/keyboard-scrolling'
import { cn } from '@/lib/utils'

/** 一页设置：可滚动，组与组之间留白。 */
export function FormPage({ className, children, ...props }: ComponentProps<'div'>) {
  return (
    <div ref={scrollableByKeyboard} className={cn('min-h-0 flex-1 overflow-y-auto focus-visible:-outline-offset-3', className)} {...props}>
      <div className="mx-auto flex w-full max-w-[640px] flex-col gap-5 px-5 pt-4 pb-6">{children}</div>
    </div>
  )
}

interface FormSectionProps {
  title?: ReactNode
  /** 标题右边的操作（"添加…"）。 */
  action?: ReactNode
  /** 框下面的说明。 */
  footer?: ReactNode
  children?: ReactNode
  className?: string
}

/** 一组相关的设置。里面放 `FormRow`，或任意占满一行的内容。 */
export function FormSection({ title, action, footer, children, className }: FormSectionProps) {
  const heading = useId()
  return (
    <section className={className} {...(title ? { 'aria-labelledby': heading } : {})}>
      {title || action ? (
        <div className="mb-1.5 flex items-end justify-between gap-3 px-2.5">
          <h2 id={heading} className="text-headline">
            {title}
          </h2>
          {action}
        </div>
      ) : null}
      {children ? <div className="divide-y divide-border rounded-row border border-card-border bg-card">{children}</div> : null}
      {footer ? <div className="mt-1.5 flex flex-col gap-1 px-2.5 text-callout text-muted-foreground">{footer}</div> : null}
    </section>
  )
}

interface ControlProps {
  id: string
  'aria-describedby'?: string
}

interface FormRowProps {
  label: ReactNode
  /** 名称下面的一句说明。 */
  description?: ReactNode
  /** 控件，或只读的取值（太长时换行）。是可以操作的控件时写成函数，把给出的属性传给它，名称与说明才会关联到控件上。 */
  children?: ReactNode | ((control: ControlProps) => ReactNode)
  /** 控件很宽（输入框、滑块）时放到名称下面。 */
  stacked?: boolean
  className?: string
}

export function FormRow({ label, description, children, stacked = false, className }: FormRowProps) {
  const id = useId()
  const describedBy = description ? `${id}-description` : undefined
  const interactive = typeof children === 'function'
  const Name = interactive ? 'label' : 'span'
  return (
    <div className={cn('flex min-h-[38px] px-3 py-2 [overflow-wrap:anywhere]', stacked ? 'flex-col gap-2' : 'items-center justify-between gap-4', className)}>
      <div className="min-w-0">
        <Name className="block text-body" {...(interactive ? { htmlFor: id } : {})}>
          {label}
        </Name>
        {description ? (
          <p id={describedBy} className="mt-0.5 text-callout text-muted-foreground">
            {description}
          </p>
        ) : null}
      </div>
      {children === undefined ? null : (
        <div
          className={cn(
            'flex min-w-0 items-center gap-2',
            stacked ? 'w-full' : 'shrink-0 justify-end text-right',
            !interactive && 'text-muted-foreground select-text',
            // 路径、地址、模型名可以很长：给名称至少留下两成的宽度。
            !interactive && !stacked && 'max-w-4/5',
          )}
        >
          {interactive ? children({ id, ...(describedBy ? { 'aria-describedby': describedBy } : {}) }) : children}
        </div>
      )}
    </div>
  )
}

/** 占满一行的内容：一段说明、一个列表里的条目。 */
export function FormContent({ className, ...props }: ComponentProps<'div'>) {
  return <div className={cn('px-3 py-2.5', className)} {...props} />
}
