/**
 * 助手的回答：Markdown，加上可以复制的代码块与排好版的公式。
 *
 * 文字一段一段到来时整篇重新解析会越来越慢，也会让已经写好的部分跟着重画：切成块之后，只有还在变的那一块重新渲染。
 */
import { Check, Copy } from 'lucide-react'
import { createContext, lazy, memo, Suspense, use, useMemo, type ComponentProps } from 'react'
import { defaultUrlTransform } from 'react-markdown'
import { ExternalLink } from '@/components/external-link'
import { MarkdownContent, markdownComponents } from '@/components/markdown'
import { Button } from '@/components/ui/button'
import { t, useLocale } from '@/lib/i18n'
import { shownImageUrl } from '@/lib/images'
import { scrollableByKeyboard } from '@/lib/keyboard-scrolling'
import { MATH, MATH_MARK, markMath, OPEN_MATH, splitBlocks } from './blocks'
import { Picture } from './files'
import type { FormulaProps } from './formula'
import { useCopy } from './use-copy'

/** 回答在哪段对话里：它写出的图片从那里取。没有时只写出图片的说明。 */
const Session = createContext<string | undefined>(undefined)

export function AnswerText({ session, children }: { session: string | undefined; children: string }) {
  const blocks = useMemo(() => splitBlocks(markMath(children)), [children])
  return (
    <Session value={session}>
      <div className="text-body leading-[1.55] wrap-anywhere select-text">
        {blocks.map((block, index) => (
          <Block key={index}>{block}</Block>
        ))}
      </div>
    </Session>
  )
}

const Block = memo(function Block({ children }: { children: string }) {
  return (
    <MarkdownContent components={components} urlTransform={keepImages}>
      {children}
    </MarkdownContent>
  )
})

/** 图片的地址原样交给 `AnswerPicture`：`file:` 也要认得。其余的照常去掉不安全的。 */
const keepImages = (url: string, attribute: string) => (attribute === 'src' ? url : defaultUrlTransform(url))

const components: ComponentProps<typeof MarkdownContent>['components'] = {
  ...markdownComponents,
  img: ({ src, alt = '' }) => <AnswerPicture src={typeof src === 'string' ? src : ''} alt={alt} />,
  // 行内的公式也写成代码（见 blocks.ts），由最前面的记号认出来。
  code: (props) =>
    typeof props.children === 'string' && props.children.startsWith(MATH_MARK) ? (
      <Formula tex={props.children.slice(MATH_MARK.length)} display={false} />
    ) : (
      <markdownComponents.code {...props} />
    ),
  pre: ({ node }) => {
    const code = node?.children[0]
    if (code?.type !== 'element') return null
    const text = code.children.map((child) => (child.type === 'text' ? child.value : '')).join('')
    const classes = code.properties.className
    const language = Array.isArray(classes) ? String(classes[0] ?? '').replace(/^language-/, '') : ''
    if (language === MATH) return <DisplayFormula tex={text.trimEnd()} />
    // 还没有写完的公式排不出来：先给原文，写完了再换。
    if (language === OPEN_MATH) return <p className="my-2 font-mono text-callout whitespace-pre-wrap text-muted-foreground">{text.trimEnd()}</p>
    return <CodeBlock language={language}>{text.trimEnd()}</CodeBlock>
  },
}

/**
 * 回答里的图片：Agent 所在机器上的文件，经 Node 取来。网址不加载：地址是模型写的，去取它就把里面的内容发了出去；给出链接，由用户决定。
 */
function AnswerPicture({ src, alt }: { src: string; alt: string }) {
  const session = use(Session)
  if (/^https?:/i.test(src)) return <ExternalLink href={src}>{alt || src}</ExternalLink>
  const isPath = src !== '' && (/^file:/i.test(src) || !/^[a-z][a-z\d+.-]*:/i.test(src))
  if (!session || !isPath) return <>{alt}</>
  const path = decoded(src)
  const name = alt || (path.split('/').at(-1) ?? path)
  return (
    <Picture url={shownImageUrl(session, path)} name={name} className="max-h-[320px] min-h-8 min-w-8" fallback={<span className="text-muted-foreground">{t('图片显示不了：{0}', path)}</span>} />
  )
}

/** 解析时路径里的空格、中文写成了 `%20` 这样的编码。 */
function decoded(path: string): string {
  try {
    return decodeURIComponent(path)
  } catch {
    return path
  }
}

const LazyFormula = lazy(() => import('./formula'))

function Formula(props: FormulaProps) {
  return (
    <Suspense fallback={<span className="font-mono text-callout">{props.tex}</span>}>
      <LazyFormula {...props} />
    </Suspense>
  )
}

/** 比面板宽的公式自己左右滚动，不把整个面板撑宽。 */
function DisplayFormula({ tex }: { tex: string }) {
  return (
    <div ref={scrollableByKeyboard} className="my-2.5 overflow-x-auto overflow-y-hidden py-0.5 text-center">
      <Formula tex={tex} display />
    </div>
  )
}

function CodeBlock({ language, children }: { language: string; children: string }) {
  // 外面的块不随语言切换重新渲染，按钮的名称要自己跟着变。
  useLocale()
  const { copied, copy } = useCopy()
  return (
    <div className="group/code relative my-2 rounded-compact bg-secondary">
      {language ? <p className="px-3 pt-2 font-mono text-caption text-faint-foreground select-none">{language}</p> : null}
      <pre ref={scrollableByKeyboard} className="overflow-x-auto px-3 py-2.5 font-mono text-callout leading-[1.5] whitespace-pre">
        <code>{children}</code>
      </pre>
      <Button
        variant="ghost"
        size="icon-small"
        className="absolute top-1.5 right-1.5 rounded-control bg-popover opacity-0 group-hover/code:opacity-100 hover:bg-popover focus-visible:opacity-100"
        aria-label={copied ? t('已复制') : t('复制代码')}
        title={copied ? t('已复制') : t('复制代码')}
        onClick={() => copy(children)}
      >
        {copied ? <Check className="icon-12" aria-hidden /> : <Copy className="icon-12" aria-hidden />}
      </Button>
    </div>
  )
}
