/** 引导每一步共用的样子：标题、说明，以及"图标、标题、说明"的一条。 */
import type { LucideIcon } from 'lucide-react'
import type { ReactNode } from 'react'

interface StepPageProps {
  title: string
  subtitle: string
  children: ReactNode
}

export function StepPage({ title, subtitle, children }: StepPageProps) {
  return (
    <>
      {/* 换到这一步时焦点先到标题上：读屏软件从头念起，方向键也能滚动这一页。它不在 Tab 的顺序里。 */}
      <h1 ref={focusTitle} tabIndex={-1} className="text-title2 font-semibold outline-none">
        {title}
      </h1>
      <p className="mt-2 text-body text-muted-foreground">{subtitle}</p>
      <div className="mt-5 flex flex-col gap-5">{children}</div>
    </>
  )
}

const focusTitle = (title: HTMLElement | null) => title?.focus({ preventScroll: true })

/** 字比正文小一号：英文与日文的说明很长，「会记录什么」要尽量在一屏里看全。 */
export function InfoRow({ icon: Icon, title, children }: { icon: LucideIcon; title: string; children: ReactNode }) {
  return (
    <section className="-mb-1 flex gap-3">
      <Icon className="icon-20 shrink-0 text-link" strokeWidth={1.6} aria-hidden />
      <div className="min-w-0">
        <h2 className="text-headline">{title}</h2>
        <p className="mt-0.5 text-callout text-muted-foreground">{children}</p>
      </div>
    </section>
  )
}
