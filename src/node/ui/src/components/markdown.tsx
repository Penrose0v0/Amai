/**
 * 笔记、助手的回答里的 Markdown。内容来自模型与用户，按不可信处理：不渲染 HTML，不加载图片（会向外发出请求）、
 * 只写出它的说明，链接交给系统浏览器。
 */
import type { ComponentProps } from 'react'
import ReactMarkdown, { type Components, type Options } from 'react-markdown'
import remarkGfm from 'remark-gfm'
import { scrollableByKeyboard } from '@/lib/keyboard-scrolling'
import { cn } from '@/lib/utils'
import { ExternalLink } from './external-link'

type Heading = ComponentProps<'h2'>

const heading = (className: string) =>
  function MarkdownHeading({ children }: Heading) {
    // 页面自己的标题层级由使用处决定，内容里的标题只取样子。
    return <p className={cn('not-first:mt-3 mb-1 font-semibold', className)}>{children}</p>
  }

/** 各种内容的样子。要另外处理其中几种的（助手回答里的代码与公式）在它上面替换。 */
export const markdownComponents = {
  h1: heading('text-title2'),
  h2: heading('text-title3'),
  h3: heading('text-headline'),
  h4: heading('text-headline'),
  h5: heading('text-headline'),
  h6: heading('text-headline'),
  p: ({ children }) => <p className="not-first:mt-2">{children}</p>,
  ul: ({ children }) => <ul className="mt-1 list-disc pl-5 marker:text-muted-foreground">{children}</ul>,
  ol: ({ children, start }) => (
    <ol start={start} className="mt-1 list-decimal pl-5 marker:text-muted-foreground">
      {children}
    </ol>
  ),
  li: ({ children }) => <li className="mt-1 pl-0.5">{children}</li>,
  blockquote: ({ children }) => <blockquote className="my-2 border-l-2 border-border pl-3 text-muted-foreground">{children}</blockquote>,
  hr: () => <hr className="my-3 border-border" />,
  code: ({ children }) => <code className="rounded-[4px] bg-secondary px-1 py-px font-mono text-[0.92em]">{children}</code>,
  pre: ({ children }) => (
    <pre ref={scrollableByKeyboard} className="my-2 overflow-x-auto rounded-compact bg-secondary p-3 font-mono text-callout whitespace-pre [&_code]:bg-transparent [&_code]:p-0 [&_code]:text-[1em]">
      {children}
    </pre>
  ),
  table: ({ children }) => (
    <div ref={scrollableByKeyboard} className="my-2 overflow-x-auto">
      <table className="text-callout">{children}</table>
    </div>
  ),
  th: ({ children, style }) => (
    <th className="border-b border-input px-2 py-1 text-left font-semibold" style={style}>
      {children}
    </th>
  ),
  td: ({ children, style }) => (
    <td className="border-b border-border px-2 py-1 align-top" style={style}>
      {children}
    </td>
  ),
  a: ({ href, children }) =>
    href && /^https?:/i.test(href) ? (
      <ExternalLink href={href} className="inline">
        {children}
      </ExternalLink>
    ) : (
      <span>{children}</span>
    ),
  img: ({ alt }) => <>{alt}</>,
} satisfies Components

/** 链接只显示文字。 */
const staticComponents: Components = { ...markdownComponents, a: ({ children }) => <span>{children}</span> }

const plugins = [remarkGfm]

interface MarkdownProps {
  children: string
  className?: string
  /** 放在可以点开的一行里时为 false：按钮里不能再有链接，拖动也不该变成选中文字。 */
  interactive?: boolean
}

export function Markdown({ children, className, interactive = true }: MarkdownProps) {
  return (
    <div className={cn('text-body wrap-anywhere', interactive && 'select-text', className)}>
      <MarkdownContent components={interactive ? markdownComponents : staticComponents}>{children}</MarkdownContent>
    </div>
  )
}

/** 没有容器的内容：一篇切成几块各自渲染时，放在同一个容器里，块与块的间距才和一整篇一样。 */
export function MarkdownContent({ children, components, urlTransform }: { children: string; components: Components } & Pick<Options, 'urlTransform'>) {
  return (
    <ReactMarkdown remarkPlugins={plugins} components={components} urlTransform={urlTransform} skipHtml>
      {children}
    </ReactMarkdown>
  )
}
