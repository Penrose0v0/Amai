/**
 * 组件测试的起点：模拟的 Hub 与 Node，加上页面需要的各个 Provider。
 *
 *   const { user, world } = await renderWithMock(<GeneralPage />)
 *   await user.click(screen.getByRole('switch', { name: '登录时打开' }))
 *
 * 写入之后的刷新走真的路径（变更订阅让查询失效），所以测到的是用户会看到的结果。`world` 用来核对模拟 Hub 里的内容，
 * 或制造别处的修改、断线。
 */
import { QueryClientProvider } from '@tanstack/react-query'
import { render } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import type { ReactNode } from 'react'
import { onTestFinished } from 'vitest'
import { TooltipProvider } from '@/components/ui/feedback'
import { setBackend } from '@/lib/backend'
import { followChanges } from '@/lib/changes'
import { applyPreferredLocale } from '@/lib/preferences'
import { createQueryClient } from '@/lib/query-client'
import { createMockBackend } from '@/mock/backend'

/** `params` 与开发页面的查询参数相同（见 src/mock/backend.ts），例如 `{ scale: 'empty', offline: '1' }`。语言缺省是中文。 */
export async function renderWithMock(ui: ReactNode, params: Record<string, string> = {}) {
  const backend = createMockBackend(new URLSearchParams({ lang: 'zh-Hans', ...params }))
  setBackend(backend)
  await applyPreferredLocale()
  const client = createQueryClient()
  const following = new AbortController()
  followChanges(client, following.signal)
  onTestFinished(() => following.abort())
  const view = render(
    <QueryClientProvider client={client}>
      <TooltipProvider delayDuration={0}>{ui}</TooltipProvider>
    </QueryClientProvider>,
  )
  return { ...view, client, world: backend.world, user: userEvent.setup() }
}
