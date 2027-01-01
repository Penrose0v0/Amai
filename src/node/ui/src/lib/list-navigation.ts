/** 用方向键在列表与网格里移动选择。 */
import { useEffect, useEffectEvent } from 'react'
import { hasCommandModifier } from './platform'

/** 网格里 `up` / `down` 是上一行、下一行；列表里与前后相同。 */
export type ListMove = 'previous' | 'next' | 'up' | 'down'

const MOVES: Record<string, ListMove> = { ArrowLeft: 'previous', ArrowRight: 'next', ArrowUp: 'up', ArrowDown: 'down' }

/** 焦点在这些控件里时方向键归它们；弹出层与对话框打开时页面不动。 */
const OWN_ARROW_KEYS = 'input, textarea, select, [contenteditable="true"], [role="radiogroup"], [role="separator"], [role="slider"], [role="tablist"]'
const TEXT_FIELD = 'input, textarea, [contenteditable="true"]'
const OPEN_LAYER = '[role="dialog"], [role="alertdialog"], [role="menu"], [role="listbox"]'

/**
 * 从 `current` 出发移动 `step` 条之后落在哪一条。没有选择时，往后是第一条；到头了不绕回去。
 * 没有可去的地方时为 undefined。
 */
export function moveSelection<Id>(order: readonly Id[], current: Id | undefined, step: number): Id | undefined {
  if (order.length === 0 || step === 0) return undefined
  const index = current === undefined ? -1 : order.indexOf(current)
  if (index < 0) return step > 0 ? order[0] : undefined
  const next = Math.min(Math.max(index + step, 0), order.length - 1)
  return next === index ? undefined : order[next]
}

/** 有没有对话框、菜单或下拉选择开着：这时窗口级的快捷键都让给它们。 */
export function hasOpenLayer(): boolean {
  return document.querySelector(OPEN_LAYER) !== null
}

/**
 * 窗口里的方向键。`move` 返回 false 表示没有可以去的地方，这次按键照常处理（滚动页面）。
 * 带修饰键的方向键另有用途（翻到前一天、后一天），不在这里处理。
 */
export function useArrowKeys(move: (direction: ListMove) => boolean): void {
  const handle = useEffectEvent((event: KeyboardEvent) => {
    const direction = MOVES[event.key]
    if (!direction || event.defaultPrevented || event.metaKey || event.ctrlKey || event.altKey) return
    if (event.target instanceof Element && event.target.closest(OWN_ARROW_KEYS)) return
    if (hasOpenLayer()) return
    if (move(direction)) event.preventDefault()
  })
  useEffect(() => {
    const listener = (event: KeyboardEvent) => handle(event)
    window.addEventListener('keydown', listener)
    return () => window.removeEventListener('keydown', listener)
  }, [])
}

/**
 * 主修饰键（⌘ 或 Ctrl）加一个键，例如 `useCommandKey('1', …)`。加方向键时，在输入框里仍是移动光标（到行首、按词）。
 * 没有动作时这次按键照常处理。
 */
export function useCommandKey(key: string, action: (() => void) | undefined): void {
  const handle = useEffectEvent((event: KeyboardEvent) => {
    if (!action || event.key.toLowerCase() !== key.toLowerCase() || event.shiftKey || !hasCommandModifier(event) || event.defaultPrevented || hasOpenLayer()) return
    if (key in MOVES && event.target instanceof Element && event.target.closest(TEXT_FIELD)) return
    event.preventDefault()
    action()
  })
  useEffect(() => {
    const listener = (event: KeyboardEvent) => handle(event)
    window.addEventListener('keydown', listener)
    return () => window.removeEventListener('keydown', listener)
  }, [])
}
