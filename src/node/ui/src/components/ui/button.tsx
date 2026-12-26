import { cva, type VariantProps } from 'class-variance-authority'
import { Slot } from 'radix-ui'
import type { ComponentProps } from 'react'
import { cn } from '@/lib/utils'

const buttonVariants = cva(
  'inline-flex shrink-0 items-center justify-center gap-1.5 whitespace-nowrap select-none disabled:pointer-events-none disabled:opacity-45 aria-disabled:opacity-45',
  {
    variants: {
      variant: {
        /** 一个区域里最重要的那个操作。 */
        primary: 'bg-primary font-medium text-primary-foreground hover:brightness-110 active:brightness-90',
        /** 其他操作。 */
        secondary: 'bg-secondary text-foreground hover:bg-secondary-hover active:brightness-90',
        /** 不重要、或成排出现的操作：悬停时才有底色。 */
        ghost: 'text-foreground hover:bg-accent active:bg-secondary-hover data-[state=open]:bg-accent',
        /** 会删除内容的操作的入口。 */
        destructive: 'bg-secondary text-destructive hover:bg-secondary-hover active:brightness-90',
        /** 确认对话框里真正执行删除的按钮。 */
        'destructive-solid': 'bg-destructive-solid font-medium text-white hover:brightness-110 active:brightness-90',
        /** 写在一句话里的操作。 */
        link: 'text-link hover:underline',
      },
      size: {
        /** 内容里的按钮。 */
        small: 'h-6 rounded-control px-2.5 text-callout',
        /** 对话框与设置页。 */
        medium: 'h-7 rounded-control px-3.5 text-body',
        large: 'h-9 rounded-compact px-5 text-body',
        /** 只有图标的：必须给 aria-label。 */
        'icon-small': 'size-[22px] rounded-full',
        icon: 'size-7 rounded-control',
        inline: 'h-auto p-0',
      },
    },
    compoundVariants: [{ variant: 'link', className: 'h-auto rounded-none px-0' }],
    defaultVariants: { variant: 'secondary', size: 'small' },
  },
)

export interface ButtonProps extends ComponentProps<'button'>, VariantProps<typeof buttonVariants> {
  asChild?: boolean
}

export function Button({ className, variant, size, asChild = false, type = 'button', ...props }: ButtonProps) {
  const classes = cn(buttonVariants({ variant, size }), className)
  return asChild ? <Slot.Root className={classes} {...props} /> : <button type={type} className={classes} {...props} />
}
