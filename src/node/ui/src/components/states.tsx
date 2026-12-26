/**
 * 内容区的几种状态。空与失败要分开：读不出来时不能让用户以为数据没了。
 *
 * 读取时先保留旧的内容（TanStack Query 的 isFetching），只有从来没有内容时才显示 LoadingState。
 */
import { CircleAlert, TriangleAlert, type LucideIcon } from 'lucide-react'
import { useEffect, useState, type ReactNode } from 'react'
import { errorText } from '@/lib/errors'
import { t } from '@/lib/i18n'
import { cn } from '@/lib/utils'
import { Button } from './ui/button'
import { Spinner } from './ui/feedback'

interface PlaceholderProps {
  icon?: LucideIcon
  title: ReactNode
  description?: ReactNode
  /** 用户可以做什么：通常是一个按钮。 */
  children?: ReactNode
  className?: string
}

/** 没有内容：说明为什么没有、怎样才会有。 */
export function EmptyState({ icon: Icon, title, description, children, className }: PlaceholderProps) {
  return (
    <div className={cn('mx-auto flex max-w-[420px] flex-col items-center px-6 py-16 text-center', className)}>
      {Icon ? <Icon className="mb-3 icon-36 text-faint-foreground" strokeWidth={1.4} aria-hidden /> : null}
      <p className="text-title2 font-semibold">{title}</p>
      {description ? <p className="mt-1.5 text-body whitespace-pre-line text-muted-foreground">{description}</p> : null}
      {children ? <div className="mt-4 flex gap-2">{children}</div> : null}
    </div>
  )
}

/** 读取失败，没有任何内容可以显示。`error` 可以是写好的说明。 */
export function ErrorState({ title, error, onRetry, className }: { title: ReactNode; error: unknown; onRetry?: () => void; className?: string }) {
  return (
    <div role="alert">
      <EmptyState icon={TriangleAlert} title={title} description={typeof error === 'string' ? error : errorText(error)} className={className}>
        {onRetry ? <Button onClick={onRetry}>{t('重试')}</Button> : null}
      </EmptyState>
    </div>
  )
}

/** 第一次读取。很快就读完时不闪一下转圈。 */
export function LoadingState({ className }: { className?: string }) {
  const [visible, setVisible] = useState(false)
  useEffect(() => {
    const timer = setTimeout(() => setVisible(true), 200)
    return () => clearTimeout(timer)
  }, [])
  return (
    <div role="status" className={cn('flex justify-center py-16', className)}>
      {visible ? <Spinner className="icon-18" aria-label={t('正在读取…')} /> : null}
    </div>
  )
}

/** 写入失败、下一页没读到：放在出错的操作旁边，内容保留。 */
export function InlineError({ error, onRetry, className }: { error: unknown; onRetry?: () => void; className?: string }) {
  return (
    <p role="alert" className={cn('flex items-start gap-1.5 text-callout text-warning', className)}>
      <CircleAlert className="relative top-[2px] icon-13" aria-hidden />
      <span className="min-w-0">
        {typeof error === 'string' ? error : errorText(error)}
        {onRetry ? (
          <Button variant="link" size="inline" className="ml-2 text-callout" onClick={onRetry}>
            {t('重试')}
          </Button>
        ) : null}
      </span>
    </p>
  )
}

/** 一句不需要用户处理的说明。 */
export function QuietNotice({ icon: Icon, children, className }: { icon: LucideIcon; children: ReactNode; className?: string }) {
  return (
    <p className={cn('flex items-start gap-1.5 px-3 text-callout text-muted-foreground', className)}>
      <Icon className="relative top-[1.5px] icon-13" aria-hidden />
      <span className="min-w-0">{children}</span>
    </p>
  )
}
