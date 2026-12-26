/**
 * 用 KaTeX 排版一条公式。脚本与字体都在安装包里，不联网；回答里真的有公式时才加载（见 answer.tsx）。
 *
 * KaTeX 直接建出节点，不经过 HTML 字符串；`trust` 关着，公式里不能放链接与图片。
 */
import katex from 'katex'
import 'katex/contrib/copy-tex'
import 'katex/dist/katex.min.css'
import { useLayoutEffect, useRef } from 'react'

export interface FormulaProps {
  tex: string
  /** 单独成块，居中显示。 */
  display: boolean
}

export default function Formula({ tex, display }: FormulaProps) {
  const target = useRef<HTMLSpanElement>(null)
  useLayoutEffect(() => {
    const element = target.current
    if (!element) return
    try {
      // 尺寸有上限：写错的（或故意的）`\rule{9999em}{…}` 不会把页面撑开。
      katex.render(tex, element, { displayMode: display, throwOnError: true, strict: 'ignore', trust: false, maxSize: 40, maxExpand: 200 })
    } catch {
      // 模型写错了，或用了 KaTeX 没有的命令：原文仍然读得懂。
      element.textContent = tex
    }
  }, [tex, display])
  return <span ref={target} />
}
