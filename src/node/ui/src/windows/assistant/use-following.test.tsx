/** 跟着最新的内容，但不和用户抢。真的滚动在 e2e/assistant.spec.ts；这里给出确定的高度，核对每一步的决定。 */
import { act, fireEvent, render, screen } from '@testing-library/react'
import { beforeEach, expect, test, vi } from 'vitest'
import { useFollowing } from './use-following'

const VISIBLE = 300
let resized: () => void
let height: number

function Conversation() {
  const { viewport, content, onScroll, follow, isAway } = useFollowing()
  return (
    <div ref={viewport} role="log" onScroll={onScroll}>
      <div ref={content} />
      {isAway ? <button onClick={follow}>回到最新</button> : null}
    </div>
  )
}

beforeEach(() => {
  height = 1000
  vi.stubGlobal(
    'ResizeObserver',
    class {
      constructor(callback: () => void) {
        resized = callback
      }
      observe() {}
      disconnect() {}
    },
  )
})

function open() {
  render(<Conversation />)
  const log = screen.getByRole('log')
  let top = 0
  Object.defineProperties(log, {
    clientHeight: { get: () => VISIBLE },
    scrollHeight: { get: () => height },
    scrollTop: {
      get: () => top,
      set: (value: number) => {
        const next = Math.min(Math.max(value, 0), Math.max(height - VISIBLE, 0))
        if (next === top) return
        top = next
        fireEvent.scroll(log)
      },
    },
  })
  const grow = (by: number) => {
    height += by
    act(() => {
      // 内容变短时，浏览器把位置收回到能到的最下面。
      if (top > height - VISIBLE) log.scrollTop = height - VISIBLE
      resized()
    })
  }
  const scrollBy = (distance: number) => act(() => void (log.scrollTop += distance))
  const fromBottom = () => height - VISIBLE - log.scrollTop
  act(() => resized())
  return { grow, scrollBy, fromBottom }
}

const button = () => screen.queryByRole('button', { name: '回到最新' })

test('stays at the newest text', () => {
  const { grow, fromBottom } = open()
  expect(fromBottom()).toBe(0)
  for (let line = 0; line < 5; line += 1) grow(20)
  expect(fromBottom()).toBe(0)
  expect(button()).toBeNull()
})

test('leaves the reader alone after the slightest scroll up', () => {
  const { grow, scrollBy, fromBottom } = open()
  scrollBy(-3)
  grow(200)
  expect(fromBottom()).toBe(203)
  // 用触控板慢慢往上，每次几个像素，其间一直有新的内容。
  for (let step = 0; step < 10; step += 1) {
    scrollBy(-4)
    grow(20)
  }
  expect(fromBottom()).toBe(443)
  expect(button()).toBeInTheDocument()
})

test('follows again once the reader is back at the bottom', () => {
  const { grow, scrollBy, fromBottom } = open()
  scrollBy(-100)
  scrollBy(50)
  grow(20)
  expect(fromBottom()).toBe(70)
  scrollBy(60)
  expect(button()).toBeNull()
  grow(200)
  expect(fromBottom()).toBe(0)
})

test('or asks to go there', () => {
  const { grow, scrollBy, fromBottom } = open()
  scrollBy(-400)
  fireEvent.click(button()!)
  expect(fromBottom()).toBe(0)
  expect(button()).toBeNull()
  grow(80)
  expect(fromBottom()).toBe(0)
})

test('text that gets shorter is not a scroll up', () => {
  const { grow, fromBottom } = open()
  grow(-200)
  expect(button()).toBeNull()
  grow(500)
  expect(fromBottom()).toBe(0)
})
