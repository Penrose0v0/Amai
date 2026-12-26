import '@testing-library/jest-dom/vitest'
import { cleanup } from '@testing-library/react'
import { afterEach, beforeEach, vi } from 'vitest'
import { setLocale } from '@/lib/i18n'

// jsdom 没有排版，也就没有这几样；组件只在它们变化时重新量一次。
class NoLayoutObserver {
  observe() {}
  unobserve() {}
  disconnect() {}
}
vi.stubGlobal('ResizeObserver', NoLayoutObserver)
vi.stubGlobal('IntersectionObserver', NoLayoutObserver)
Element.prototype.scrollIntoView = () => {}
Element.prototype.hasPointerCapture = () => false
Element.prototype.releasePointerCapture = () => {}

beforeEach(async () => {
  await setLocale('zh-Hans')
})

afterEach(() => {
  cleanup()
  localStorage.clear()
  sessionStorage.clear()
})
