/** 每个窗口的启动：接上 Node、换好语言，再画界面。入口文件只调用 `startWindow`。 */
import { QueryClientProvider } from '@tanstack/react-query'
import { Component, StrictMode, type ComponentType, type ReactNode } from 'react'
import { createRoot } from 'react-dom/client'
import { Button } from '@/components/ui/button'
import { TooltipProvider } from '@/components/ui/feedback'
import '@/styles/index.css'
import { connectBackend } from './backend'
import { followChanges } from './changes'
import { t, useLocale } from './i18n'
import { setPlatform } from './platform'
import { applyPreferredLocale, followPreferences } from './preferences'
import { createQueryClient } from './query-client'

interface WindowOptions {
  /** 显示 Hub 上的内容（活动、记忆、设置……）的窗口跟着变更更新；配对、加入 Hub 这样的小窗口不需要。 */
  followsHub: boolean
}

export async function startWindow(Content: ComponentType, { followsHub }: WindowOptions): Promise<void> {
  const container = document.getElementById('root')
  if (!container) throw new Error('the page has no #root element')
  setPlatform()
  try {
    await connectBackend()
    await applyPreferredLocale()
  } catch (error) {
    // 走到这里说明安装坏了（界面与 Node 的版本不一致、译文读不出来）：没有译文可用，只能给出原文。
    container.textContent = `Amai could not open this window. ${error instanceof Error ? error.message : ''}`
    throw error
  }
  const client = createQueryClient()
  followPreferences(client)
  if (followsHub) followChanges(client, new AbortController().signal)

  createRoot(container).render(
    <StrictMode>
      <QueryClientProvider client={client}>
        <TooltipProvider delayDuration={500}>
          <Localized content={Content} />
        </TooltipProvider>
      </QueryClientProvider>
    </StrictMode>,
  )
}

/** 语言变了就从这里重新渲染整棵树，页面的状态保留。元素要在这里创建：从外面传进来的是同一个元素，React 会跳过它。 */
function Localized({ content: Content }: { content: ComponentType }) {
  useLocale()
  return (
    <ErrorBoundary>
      <Content />
    </ErrorBoundary>
  )
}

/** 一个页面出错时不留下空白的窗口。 */
export class ErrorBoundary extends Component<{ children: ReactNode }, { failed: boolean }> {
  override state = { failed: false }

  static getDerivedStateFromError() {
    return { failed: true }
  }

  override render() {
    if (!this.state.failed) return this.props.children
    return (
      <div role="alert" className="flex h-full flex-col items-center justify-center gap-3 p-6">
        <p className="text-body text-muted-foreground">{t('出错了，请重试。')}</p>
        <Button onClick={() => this.setState({ failed: false })}>{t('重试')}</Button>
      </div>
    )
  }
}
