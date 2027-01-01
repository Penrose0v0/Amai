import '@testing-library/jest-dom/vitest'
import { cleanup, configure } from '@testing-library/react'
import { afterEach, beforeEach, vi } from 'vitest'
import { resetAgentState } from '@/lib/agent'
import { resetApps } from '@/lib/apps'
import { setLocale } from '@/lib/i18n'
import { resetNodeStatus } from '@/lib/node-status'
import { setPlatform } from '@/lib/platform'

/** 测试里的"现在"：2026 年 12 月 4 日（星期五）18:00，东京时间。计时器照常走，只有日期是固定的。 */
export const NOW = new Date('2026-12-04T18:00:00+09:00')

// 缺省只等 1 秒。一段回答要分几十次画出来，机器忙的时候不够；没有出现的照样失败，只是晚一点。
configure({ asyncUtilTimeout: 5_000 })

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
  vi.useFakeTimers({ toFake: ['Date'], now: NOW })
  setPlatform('macos')
  await setLocale('zh-Hans')
})

afterEach(() => {
  cleanup()
  resetNodeStatus()
  resetAgentState()
  resetApps()
  resetAgentState()
  localStorage.clear()
  sessionStorage.clear()
  vi.useRealTimers()
})
