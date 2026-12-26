/** 一条屏幕记录的画面与标题：缩略图与检索结果共用。 */
import type { ReactNode } from 'react'
import { ImageIssueLabel, ObservationImage } from '@/components/observation-image'
import type { ObservationHit } from '@/gen/amai/v1/observation_pb'
import { IMAGE_HEIGHT, type ImageIssue } from '@/lib/images'
import { cn } from '@/lib/utils'
import { excerptText } from './record-text'

/** 有截图时是截图；没有时显示文字摘录，并注明为什么没有截图。 */
export function RecordPreview({ hit, width, height, children }: { hit: ObservationHit; width?: number; height: number; children?: ReactNode }) {
  return (
    <span className="relative block shrink-0 overflow-hidden rounded-compact bg-muted" style={{ width, height }}>
      <ObservationImage
        id={hit.id}
        maxHeight={IMAGE_HEIGHT.tile}
        alt=""
        className="size-full object-cover object-top"
        fallback={(issue) => <TextPreview excerpt={excerptText(hit.excerpt)} issue={issue} />}
      />
      {children}
      <span className="absolute inset-0 rounded-compact ring-1 ring-border ring-inset" aria-hidden />
    </span>
  )
}

function TextPreview({ excerpt, issue }: { excerpt: string; issue: ImageIssue }) {
  return (
    <span className={cn('flex size-full flex-col gap-1.5 p-2.5', excerpt === '' && 'items-center justify-center')}>
      {excerpt === '' ? null : (
        <span className="min-h-0 flex-1">
          {/* 高度取整到行：最后一行不会只露出半截。 */}
          <span className="block max-h-[round(down,100%,1lh)] overflow-hidden text-caption text-muted-foreground">{excerpt}</span>
        </span>
      )}
      <ImageIssueLabel issue={issue} />
    </span>
  )
}

const graphemes = new Intl.Segmenter(undefined, { granularity: 'grapheme' })
/** 省略号后面留多宽的文字，以字号为单位：全角字一个，其余约半个。 */
const TAIL_WIDTH = 8

/**
 * 放不下时省略中间：窗口标题的开头是文档，结尾常常是项目或网站，两头都比中间有用。
 * CSS 只会省略末尾，所以分成两段，前一段缩短、后一段一直在。窄到只放得下一段时（最小窗口里的检索结果）按平常的办法省略末尾，留下开头。
 */
export function WindowTitle({ title, className }: { title: string; className?: string }) {
  const [head, tail] = splitTitle(title)
  return (
    <span className={cn('@container min-w-0 flex-1', className)} title={title || undefined}>
      <span className="block overflow-hidden text-ellipsis whitespace-pre @min-[150px]:flex">
        <span className="@min-[150px]:overflow-hidden @min-[150px]:text-ellipsis">{head}</span>
        <span className="@min-[150px]:shrink-0">{tail}</span>
      </span>
    </span>
  )
}

function splitTitle(title: string): [string, string] {
  const characters = Array.from(graphemes.segment(title), (part) => part.segment)
  let start = characters.length
  for (let width = 0; start > 0 && width < TAIL_WIDTH; start -= 1) width += characters[start - 1]!.codePointAt(0)! >= 0x2e80 ? 1 : 0.55
  return [characters.slice(0, start).join(''), characters.slice(start).join('')]
}
