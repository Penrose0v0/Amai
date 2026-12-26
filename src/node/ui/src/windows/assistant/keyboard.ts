import { type RefObject, useEffect, useEffectEvent } from 'react'
import { hasOpenLayer } from '@/lib/list-navigation'
import { isComposing } from '@/lib/platform'

/** Esc 收起面板。输入法正在组字时它是放弃这次输入；开着菜单、对话框时先关掉它们。 */
export function useEscape(close: () => void): void {
  const handle = useEffectEvent((event: KeyboardEvent) => {
    if (event.key !== 'Escape' || isComposing(event) || event.defaultPrevented || hasOpenLayer()) return
    event.preventDefault()
    close()
  })
  useEffect(() => {
    const listener = (event: KeyboardEvent) => handle(event)
    // 捕获阶段：等菜单自己处理完再看，它已经关上了，会连面板一起收起。
    window.addEventListener('keydown', listener, true)
    return () => window.removeEventListener('keydown', listener, true)
  }, [])
}

/**
 * 点按钮、点空白处都不把键盘从输入框拿走：点了"复制"接着打字，字仍然进输入框。
 * 不能等到按键时再把焦点放回去——输入法的第一个字母会直接上屏。
 */
export function useKeyboardStaysIn(input: RefObject<HTMLElement | null>): void {
  useEffect(() => {
    const isReading = ({ target }: Event) => target instanceof Element && target.closest('input, textarea, .select-text') !== null
    const keep = (event: MouseEvent) => {
      if (document.activeElement === input.current && !isReading(event)) event.preventDefault()
    }
    // 在回答上点了一下、没有选中文字：键盘回到输入框。
    const giveBack = (event: MouseEvent) => {
      if (isReading(event) && document.activeElement === document.body && window.getSelection()?.isCollapsed !== false) input.current?.focus()
    }
    document.addEventListener('mousedown', keep)
    document.addEventListener('mouseup', giveBack)
    return () => {
      document.removeEventListener('mousedown', keep)
      document.removeEventListener('mouseup', giveBack)
    }
  }, [input])
}
