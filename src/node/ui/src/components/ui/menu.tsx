/** 菜单、下拉选择与弹出层：同一种外观。 */
import { Check, ChevronsUpDown, ChevronRight } from 'lucide-react'
import { ContextMenu as ContextMenuPrimitive, DropdownMenu, Popover as PopoverPrimitive, Select as SelectPrimitive } from 'radix-ui'
import type { ComponentProps, ReactNode } from 'react'
import { cn } from '@/lib/utils'

const surface = 'z-50 rounded-compact bg-popover text-body text-foreground shadow-popover animate-appear'
const item =
  'relative flex min-h-[24px] items-center gap-2 rounded-control py-0.5 pr-3 pl-6 outline-none data-disabled:opacity-45 data-highlighted:bg-primary data-highlighted:text-primary-foreground'
const indicator = 'absolute left-1.5 flex items-center'

/**
 * 收起时焦点已经去了别处（选中的一项打开了对话框，或用户马上去了下一个输入框），就不还给打开菜单的按钮：对话框会把被要走的焦点
 * 拉回输入框并选中里面的文字，用户刚打的几个字随之被下一个键盖掉。
 */
function leaveFocusElsewhere(event: Event): void {
  if (document.activeElement !== document.body) event.preventDefault()
}

export const Menu = DropdownMenu.Root
export const MenuTrigger = DropdownMenu.Trigger
export const MenuGroup = DropdownMenu.Group
export const MenuRadioGroup = DropdownMenu.RadioGroup
export const MenuSub = DropdownMenu.Sub

export function MenuContent({ className, sideOffset = 4, align = 'start', ...props }: ComponentProps<typeof DropdownMenu.Content>) {
  return (
    <DropdownMenu.Portal>
      <DropdownMenu.Content
        sideOffset={sideOffset}
        align={align}
        collisionPadding={8}
        className={cn(surface, 'max-h-(--radix-dropdown-menu-content-available-height) min-w-40 overflow-y-auto p-1', className)}
        onCloseAutoFocus={leaveFocusElsewhere}
        {...props}
      />
    </DropdownMenu.Portal>
  )
}

export function MenuItem({ className, destructive = false, ...props }: ComponentProps<typeof DropdownMenu.Item> & { destructive?: boolean }) {
  return <DropdownMenu.Item className={cn(item, destructive && 'text-destructive', className)} {...props} />
}

export function MenuCheckboxItem({ className, children, ...props }: ComponentProps<typeof DropdownMenu.CheckboxItem>) {
  return (
    <DropdownMenu.CheckboxItem className={cn(item, className)} {...props}>
      <DropdownMenu.ItemIndicator className={indicator}>
        <Check className="icon-13" aria-hidden />
      </DropdownMenu.ItemIndicator>
      {children}
    </DropdownMenu.CheckboxItem>
  )
}

export function MenuRadioItem({ className, children, ...props }: ComponentProps<typeof DropdownMenu.RadioItem>) {
  return (
    <DropdownMenu.RadioItem className={cn(item, className)} {...props}>
      <DropdownMenu.ItemIndicator className={indicator}>
        <Check className="icon-13" aria-hidden />
      </DropdownMenu.ItemIndicator>
      {children}
    </DropdownMenu.RadioItem>
  )
}

export function MenuLabel({ className, ...props }: ComponentProps<typeof DropdownMenu.Label>) {
  return <DropdownMenu.Label className={cn('px-6 pt-1.5 pb-0.5 text-sub text-muted-foreground', className)} {...props} />
}

export function MenuSeparator({ className, ...props }: ComponentProps<typeof DropdownMenu.Separator>) {
  return <DropdownMenu.Separator className={cn('mx-2 my-1 h-px bg-border', className)} {...props} />
}

export function MenuSubTrigger({ className, children, ...props }: ComponentProps<typeof DropdownMenu.SubTrigger>) {
  return (
    <DropdownMenu.SubTrigger className={cn(item, 'pr-1.5 data-[state=open]:bg-accent', className)} {...props}>
      {children}
      <ChevronRight className="ml-auto icon-13" aria-hidden />
    </DropdownMenu.SubTrigger>
  )
}

export function MenuSubContent({ className, ...props }: ComponentProps<typeof DropdownMenu.SubContent>) {
  return (
    <DropdownMenu.Portal>
      <DropdownMenu.SubContent collisionPadding={8} className={cn(surface, 'min-w-32 p-1', className)} {...props} />
    </DropdownMenu.Portal>
  )
}

// 右键菜单：只放在别处也能做的操作，不是唯一的入口。

export const ContextMenu = ContextMenuPrimitive.Root
export const ContextMenuTrigger = ContextMenuPrimitive.Trigger

export function ContextMenuContent({ className, ...props }: ComponentProps<typeof ContextMenuPrimitive.Content>) {
  return (
    <ContextMenuPrimitive.Portal>
      <ContextMenuPrimitive.Content collisionPadding={8} className={cn(surface, 'min-w-40 p-1', className)} onCloseAutoFocus={leaveFocusElsewhere} {...props} />
    </ContextMenuPrimitive.Portal>
  )
}

export function ContextMenuItem({ className, ...props }: ComponentProps<typeof ContextMenuPrimitive.Item>) {
  return <ContextMenuPrimitive.Item className={cn(item, className)} {...props} />
}

// 弹出层

export const Popover = PopoverPrimitive.Root
export const PopoverTrigger = PopoverPrimitive.Trigger
export const PopoverAnchor = PopoverPrimitive.Anchor

export function PopoverContent({ className, sideOffset = 6, align = 'center', ...props }: ComponentProps<typeof PopoverPrimitive.Content>) {
  return (
    <PopoverPrimitive.Portal>
      <PopoverPrimitive.Content
        sideOffset={sideOffset}
        align={align}
        collisionPadding={8}
        className={cn(surface, 'max-h-(--radix-popover-content-available-height) w-80 overflow-y-auto rounded-row p-4', className)}
        {...props}
      />
    </PopoverPrimitive.Portal>
  )
}

// 下拉选择

interface SelectProps<Value extends string> extends Omit<ComponentProps<typeof SelectPrimitive.Root>, 'value' | 'onValueChange' | 'children'> {
  value: Value
  onValueChange: (value: Value) => void
  options: readonly { value: Value; label: ReactNode; disabled?: boolean }[]
  /** 没有可见的标签时必须给。 */
  'aria-label'?: string
  'aria-labelledby'?: string
  'aria-describedby'?: string
  id?: string
  placeholder?: string
  className?: string
}

/** 系统弹出按钮的样子：当前的取值加一对上下箭头。选项很少变化时用它，操作用 Menu。 */
export function Select<Value extends string>({ value, onValueChange, options, className, placeholder, id, ...props }: SelectProps<Value>) {
  const { 'aria-label': label, 'aria-labelledby': labelledBy, 'aria-describedby': describedBy, ...root } = props
  return (
    <SelectPrimitive.Root value={value} onValueChange={(next) => onValueChange(next as Value)} {...root}>
      <SelectPrimitive.Trigger
        id={id}
        aria-label={label}
        aria-labelledby={labelledBy}
        aria-describedby={describedBy}
        className={cn(
          'inline-flex h-6 max-w-full min-w-0 items-center justify-between gap-1.5 rounded-control bg-secondary pr-1.5 pl-2.5 text-body hover:bg-secondary-hover disabled:opacity-45',
          className,
        )}
      >
        <span className="truncate">
          <SelectPrimitive.Value placeholder={placeholder} />
        </span>
        <ChevronsUpDown className="icon-12 text-muted-foreground" aria-hidden />
      </SelectPrimitive.Trigger>
      <SelectPrimitive.Portal>
        <SelectPrimitive.Content
          position="popper"
          sideOffset={4}
          collisionPadding={8}
          className={cn(surface, 'max-h-(--radix-select-content-available-height) min-w-(--radix-select-trigger-width)')}
          onCloseAutoFocus={leaveFocusElsewhere}
        >
          <SelectPrimitive.Viewport className="p-1">
            {options.map((option) => (
              <SelectPrimitive.Item key={option.value} value={option.value} disabled={option.disabled} className={item}>
                <SelectPrimitive.ItemIndicator className={indicator}>
                  <Check className="icon-13" aria-hidden />
                </SelectPrimitive.ItemIndicator>
                <SelectPrimitive.ItemText>{option.label}</SelectPrimitive.ItemText>
              </SelectPrimitive.Item>
            ))}
          </SelectPrimitive.Viewport>
        </SelectPrimitive.Content>
      </SelectPrimitive.Portal>
    </SelectPrimitive.Root>
  )
}
