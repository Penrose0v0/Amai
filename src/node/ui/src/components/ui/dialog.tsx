/** 对话框（一个小任务）与确认框（一个问题）。 */
import { AlertDialog as AlertPrimitive, Dialog as DialogPrimitive } from 'radix-ui'
import { useLayoutEffect, useRef, useState, type ComponentProps, type ReactNode, type RefObject } from 'react'
import { t } from '@/lib/i18n'
import { scrollableByKeyboard } from '@/lib/keyboard-scrolling'
import { isComposing } from '@/lib/platform'
import { cn } from '@/lib/utils'
import { Button } from './button'
import { Spinner } from './feedback'

const overlay = 'fixed inset-0 z-40 bg-scrim animate-appear'
/** 主要操作在 macOS 上放最右边，在 Windows 上放在取消的左边；书写的顺序都是先取消、后主要操作。 */
const actions = 'flex shrink-0 items-center justify-end gap-2 windows:flex-row-reverse windows:justify-start'
/** 里面没有可用的控件时（正在进行），焦点放在对话框本身：它不是控件，不画焦点的边框。 */
const panel =
  'fixed top-1/2 left-1/2 z-50 flex max-h-[calc(100vh-48px)] max-w-[calc(100vw-48px)] -translate-x-1/2 -translate-y-1/2 flex-col rounded-card bg-popover text-body shadow-dialog animate-appear focus-visible:outline-none'

/**
 * 关闭之后把焦点还给打开对话框的地方。Radix 只还给 `DialogTrigger`，而这里的对话框多半由状态打开、没有触发按钮：
 * 不处理的话焦点会落到页面上，用键盘的人得从头找起。
 */
function useFocusReturn() {
  const originRef = useRef<HTMLElement | null>(null)
  const restore = (event: Event) => {
    event.preventDefault()
    // 关闭的同时去了别处（打开新建的那一份）：焦点已经在那里，不抢回来。
    if (document.activeElement === document.body) originRef.current?.focus({ preventScroll: true })
  }
  return { originRef, restore }
}

/** 放在内容里：第一次渲染时记下焦点在哪。提交之后就晚了，焦点可能已经进到对话框里（`autoFocus`）。 */
function FocusOrigin({ originRef }: { originRef: RefObject<HTMLElement | null> }) {
  const [origin] = useState(focusedControl)
  useLayoutEffect(() => {
    originRef.current = origin
  }, [originRef, origin])
  return null
}

/** 最近一次得到焦点的。第一次用到的对话框要先加载，渲染时可能正好在菜单已经收起、焦点还没有还回去的一瞬间。 */
let lastFocused: Element | null = null
document.addEventListener('focusin', (event) => {
  lastFocused = event.target as Element
})

/** 有焦点的控件。在菜单里时是打开菜单的那个按钮：选中一项之后菜单就没有了。 */
function focusedControl(): HTMLElement | null {
  let element = document.activeElement === document.body ? lastFocused : document.activeElement
  for (let menu = element?.closest('[role="menu"]'); menu; menu = element?.closest('[role="menu"]')) {
    element = document.getElementById(menu.getAttribute('aria-labelledby') ?? '')
  }
  return element instanceof HTMLElement ? element : null
}

export const Dialog = DialogPrimitive.Root
export const DialogTrigger = DialogPrimitive.Trigger
export const DialogClose = DialogPrimitive.Close

interface DialogContentProps extends Omit<ComponentProps<typeof DialogPrimitive.Content>, 'title'> {
  title: ReactNode
  description?: ReactNode
  /** 下方的按钮，先取消、后主要操作（两个系统的左右顺序由样式处理）。 */
  footer?: ReactNode
  /** 正在提交、不能中途离开时为 true：Esc 与点击外面都不关闭。 */
  locked?: boolean
}

export function DialogContent({ title, description, footer, locked = false, className, children, ...props }: DialogContentProps) {
  const { originRef, restore } = useFocusReturn()
  const keep = (event: Event) => {
    if (locked) event.preventDefault()
  }
  return (
    <DialogPrimitive.Portal>
      <DialogPrimitive.Overlay className={overlay} />
      <DialogPrimitive.Content
        className={cn(panel, 'w-[460px]', className)}
        onEscapeKeyDown={(event) => {
          // 组字时的 Esc 取消的是输入法里的几个字：对话框要是跟着关上，已经写好的内容就没有了。
          if (isComposing(event)) event.preventDefault()
          else keep(event)
        }}
        onInteractOutside={keep}
        onCloseAutoFocus={restore}
        {...(description ? {} : { 'aria-describedby': undefined })}
        {...props}
      >
        <FocusOrigin originRef={originRef} />
        <header className="px-5 pt-5">
          <DialogPrimitive.Title className="text-title3 font-semibold">{title}</DialogPrimitive.Title>
          {description ? <DialogPrimitive.Description className="mt-1.5 text-body text-muted-foreground">{description}</DialogPrimitive.Description> : null}
        </header>
        <div ref={scrollableByKeyboard} className="min-h-0 flex-1 overflow-y-auto focus-visible:-outline-offset-3">
          <div className="px-5 py-4">{children}</div>
        </div>
        {footer ? <DialogFooter>{footer}</DialogFooter> : null}
      </DialogPrimitive.Content>
    </DialogPrimitive.Portal>
  )
}

export function DialogFooter({ className, ...props }: ComponentProps<'footer'>) {
  return <footer className={cn(actions, 'border-t border-border px-5 py-3', className)} {...props} />
}

interface ConfirmDialogProps {
  open: boolean
  onOpenChange: (open: boolean) => void
  title: ReactNode
  /** 会发生什么、能不能撤销。 */
  description?: ReactNode
  children?: ReactNode
  confirmLabel: ReactNode
  cancelLabel?: ReactNode
  /** 删除之类不能撤销的操作：红色按钮，焦点先放在"取消"上。 */
  destructive?: boolean
  /** 正在执行：按钮转圈，不能关闭。 */
  pending?: boolean
  /** 执行失败的说明：留在对话框里，用户可以再试。 */
  error?: ReactNode
  onConfirm: () => void
}

/** 执行之前问一次。打开与关闭由使用处控制：成功之后再关，失败时留着并显示原因。 */
export function ConfirmDialog({
  open,
  onOpenChange,
  title,
  description,
  children,
  confirmLabel,
  cancelLabel,
  destructive = false,
  pending = false,
  error,
  onConfirm,
}: ConfirmDialogProps) {
  const { originRef, restore } = useFocusReturn()
  return (
    <AlertPrimitive.Root open={open} onOpenChange={(next) => (pending ? undefined : onOpenChange(next))}>
      <AlertPrimitive.Portal>
        <AlertPrimitive.Overlay className={overlay} />
        <AlertPrimitive.Content className={cn(panel, 'w-[400px] p-5')} onCloseAutoFocus={restore} {...(description ? {} : { 'aria-describedby': undefined })}>
          <FocusOrigin originRef={originRef} />
          <AlertPrimitive.Title className="text-headline">{title}</AlertPrimitive.Title>
          {description ? <AlertPrimitive.Description className="mt-1.5 text-callout whitespace-pre-line text-muted-foreground">{description}</AlertPrimitive.Description> : null}
          {children ? (
            <div ref={scrollableByKeyboard} className="mt-3 min-h-0 overflow-y-auto">
              {children}
            </div>
          ) : null}
          {error ? (
            <p role="alert" className="mt-3 text-callout text-destructive">
              {error}
            </p>
          ) : null}
          <div className={cn(actions, 'mt-5')}>
            <AlertPrimitive.Cancel asChild>
              <Button size="medium" disabled={pending}>
                {cancelLabel ?? t('取消')}
              </Button>
            </AlertPrimitive.Cancel>
            <Button size="medium" variant={destructive ? 'destructive-solid' : 'primary'} disabled={pending} onClick={onConfirm}>
              {pending ? <Spinner className="icon-13" /> : null}
              {confirmLabel}
            </Button>
          </div>
        </AlertPrimitive.Content>
      </AlertPrimitive.Portal>
    </AlertPrimitive.Root>
  )
}
