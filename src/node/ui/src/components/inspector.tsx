/** 主窗口右侧的检查器里的内容。它在窗口里的位置与宽度见 windows/main/frame.tsx 的 `InspectorLayout`。 */
import { X } from 'lucide-react'
import { useEffect, useEffectEvent, type ReactNode } from 'react'
import { t } from '@/lib/i18n'
import { hasOpenLayer } from '@/lib/list-navigation'
import { isComposing } from '@/lib/platform'
import { cn } from '@/lib/utils'
import { Button } from './ui/button'
import { Tooltip } from './ui/feedback'

/**
 * 检查器的骨架：顶部一行标题与关闭按钮，下面是滚动的内容。Esc 关闭。
 * 换了一条内容时给它不同的 `key`，滚动的位置才会回到顶部。
 */
export function Inspector({ title, onClose, children }: { title: ReactNode; onClose: () => void; children: ReactNode }) {
  const close = useEffectEvent(onClose)
  useEffect(() => {
    const onKeyDown = (event: KeyboardEvent) => {
      // 对话框、菜单打开时 Esc 归它们；搜索框里有字时先清空搜索框（它会标记已处理）。
      if (event.key !== 'Escape' || event.defaultPrevented || isComposing(event) || hasOpenLayer()) return
      // 同样标记：一次按键只退一步，检查器下面的页面（例如人物页）不再跟着返回。
      event.preventDefault()
      close()
    }
    window.addEventListener('keydown', onKeyDown)
    return () => window.removeEventListener('keydown', onKeyDown)
  }, [])
  return (
    <>
      <header className="flex shrink-0 items-center justify-between border-b border-border px-4 py-2.5">
        <h2 className="text-sub font-semibold text-muted-foreground">{title}</h2>
        <Tooltip content={t('关闭详情')}>
          <Button variant="secondary" size="icon-small" aria-label={t('关闭详情')} onClick={onClose}>
            <X className="icon-12" strokeWidth={2.5} aria-hidden />
          </Button>
        </Tooltip>
      </header>
      <div className="min-h-0 flex-1 overflow-y-auto">
        <div className="flex flex-col gap-5 p-4">{children}</div>
      </div>
    </>
  )
}

/** 检查器里的一节：小标题（可选的操作在右）加内容。靠留白而不是分隔线分开。 */
export function InspectorSection({ title, action, children, className }: { title: ReactNode; action?: ReactNode; children: ReactNode; className?: string }) {
  return (
    <section className={cn('flex flex-col gap-2', className)}>
      <div className="flex items-baseline justify-between gap-2">
        <h3 className="text-sub font-semibold text-muted-foreground">{title}</h3>
        {action}
      </div>
      {children}
    </section>
  )
}
