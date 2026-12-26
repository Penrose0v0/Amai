/**
 * 屏幕记录的滚动区域：只渲染看得见的那几行，并让选中的那一条一直在看得见的地方。
 *
 * - 几千条记录滚下来，页面里也只有几十张图像；滚得很快时先不取，慢下来再取；
 * - 换了一批结果时回到顶部，接上下一页时不动；
 * - 宽度变了（打开检查器、调整窗口）一排的张数跟着变，正在看的那一条留在原来的高度，不会一下子找不到；
 * - 接近末尾时读下一页。
 */
import { useEffect, useEffectEvent, useLayoutEffect, useMemo, useRef, useState, type ReactNode, type UIEvent } from 'react'
import { flushSync } from 'react-dom'
import { Card } from '@/components/card'
import { LAYOUT, PageScroll, pagePadding } from '@/components/layout'
import { HoldImages } from '@/components/observation-image'
import { InlineError } from '@/components/states'
import { Button } from '@/components/ui/button'
import { Spinner } from '@/components/ui/feedback'
import { errorText } from '@/lib/errors'
import { t } from '@/lib/i18n'
import { useArrowKeys } from '@/lib/list-navigation'
import { neighbour, visibleItems, type RecordLayout } from './record-layout'
import type { Records } from './use-records'

/** 滚过这么多才重新渲染一次。 */
const STEP = 120
/** 看得见的范围上下各多渲染这么多：正常滚动时，图像在进入视野之前就取好了。 */
const OVERSCAN = 600
/** 一次滚动比这更快（像素每毫秒）时先不取图像：预先画好的那一段来不及用上，取了也看不到。 */
const FAST = 4
/** 不再那么快之后，隔这么久（毫秒）开始取。 */
const REST = 120
/** 把一条滚进视野时上下留出的距离；上面放得下分组的标题。 */
const REVEAL = { above: 48, below: 16 }

interface RecordScrollProps {
  records: Records
  /** 按内容区的宽度排版。内容没有变时要保持同一个函数。 */
  place: (width: number) => RecordLayout
  /** 内容放在一张卡片里。 */
  card?: boolean
  children: (items: RecordLayout['items']) => ReactNode
}

export function RecordScroll({ records, place, card = false, children }: RecordScrollProps) {
  const { sequence, selection } = records
  const scroller = useRef<HTMLDivElement>(null)
  const content = useRef<HTMLDivElement>(null)
  const [size, setSize] = useState({ width: 0, height: 0 })
  const [position, setPosition] = useState(0)
  const top = useRef(0)
  const layout = useMemo(() => place(Math.min(size.width - 2 * pagePadding(size.width), LAYOUT.boardWidth)), [place, size.width])
  const measured = size.width > 0

  useLayoutEffect(() => {
    const element = scroller.current
    if (!element) return
    const measure = () => {
      const { clientWidth: width, clientHeight: height } = element
      setSize((current) => (current.width === width && current.height === height ? current : { width, height }))
    }
    measure()
    // 在这一帧画出来之前就按新的宽度排好，否则打开检查器时会先闪一下旧的排版。
    const observer = new ResizeObserver(() => flushSync(measure))
    observer.observe(element)
    return () => observer.disconnect()
  }, [])

  const drawn = useRef({ layout, sequence, selection, width: size.width })
  useLayoutEffect(() => {
    const before = drawn.current
    drawn.current = { layout, sequence, selection, width: size.width }
    const element = scroller.current
    if (!element || !measured) return
    const offset = content.current?.offsetTop ?? 0
    const placed = (key: string | undefined) => (key === undefined ? undefined : layout.items.find((item) => item.key === key))
    const newResults = before.sequence !== sequence
    let next = newResults ? 0 : top.current
    let reveals = newResults || before.width === 0 || before.selection !== selection
    if (!newResults && before.width > 0 && before.width !== size.width) {
      const seen = visibleItems(before.layout.items, next - offset, next - offset + size.height)
      const selected = seen.find((item) => item.key === selection)
      const anchor = selected ?? seen.find((item) => item.kind === 'record' && item.top >= next - offset)
      const moved = placed(anchor?.key)
      if (anchor && moved) next += moved.top - anchor.top
      reveals ||= selected !== undefined
    }
    const target = reveals ? placed(selection) : undefined
    if (target) {
      const start = offset + target.top - REVEAL.above
      const end = offset + target.top + target.height + REVEAL.below
      if (start < next) next = start
      else if (end > next + size.height) next = end - size.height
    }
    next = Math.max(0, next)
    if (next === top.current) return
    element.scrollTop = next
    top.current = element.scrollTop
    setPosition(step(top.current))
  }, [layout, sequence, selection, size, measured])

  // 焦点跟着选择走：停在上一条的话，按空格打开的就不是正看着的这一条。关掉详情之后回到它原来的那一条上。
  const focused = useRef(selection)
  useEffect(() => {
    const target = selection ?? focused.current
    focused.current = selection
    const list = content.current
    if (target === undefined || !list) return
    if (document.activeElement !== document.body && !list.contains(document.activeElement)) return
    const element = [...list.querySelectorAll<HTMLElement>('[data-record]')].find((candidate) => candidate.dataset.record === target)
    element?.focus({ preventScroll: true })
  }, [selection])

  useArrowKeys((direction) => {
    const target = neighbour(layout, selection, direction)
    if (target) records.select(target.key)
    return target !== undefined
  })

  const nearEnd = measured && position + STEP + size.height + OVERSCAN >= layout.height
  const readMore = useEffectEvent(records.readMore)
  useEffect(() => {
    if (nearEnd && records.canReadMore) readMore()
  }, [nearEnd, records.canReadMore, layout])

  const scrolledAt = useRef(0)
  /** 最近一次滚得很快是什么时候；0 是没有。 */
  const [rushedAt, setRushedAt] = useState(0)
  useEffect(() => {
    if (rushedAt === 0) return
    const timer = setTimeout(() => setRushedAt(0), REST)
    return () => clearTimeout(timer)
  }, [rushedAt])
  const onScroll = (event: UIEvent<HTMLDivElement>) => {
    const { scrollTop } = event.currentTarget
    // 停了很久之后的第一下（拖动滚动条、翻一整页）也要算得出快慢，间隔最多按 50 毫秒算。
    const elapsed = Math.min(event.timeStamp - scrolledAt.current, 50)
    if (Math.abs(scrollTop - top.current) > FAST * elapsed) setRushedAt(event.timeStamp)
    scrolledAt.current = event.timeStamp
    top.current = scrollTop
    setPosition(step(scrollTop))
  }

  const list = (
    <div ref={content} className="relative" style={{ height: layout.height }}>
      <HoldImages value={rushedAt !== 0}>
        {measured ? children(visibleItems(layout.items, position - OVERSCAN, position + STEP + size.height + OVERSCAN)) : null}
      </HoldImages>
    </div>
  )
  return (
    <PageScroll ref={scroller} className="relative" onScroll={onScroll}>
      {card ? <Card>{list}</Card> : list}
      <div className="px-1 pt-4">
        <Footer records={records} />
      </div>
    </PageScroll>
  )
}

/** 列表末尾。自动读下一页失败时保留已有的结果，单独提示。 */
function Footer({ records }: { records: Records }) {
  if (records.readMoreError) return <InlineError error={t('后面的结果没有读出来：{0}', errorText(records.readMoreError))} onRetry={records.readMore} />
  if (records.readingMore) {
    return (
      <div role="status" className="flex h-5 items-center justify-center">
        <Spinner aria-label={t('正在读取…')} />
      </div>
    )
  }
  if (records.hasMore) {
    return (
      <Button variant="link" size="inline" className="h-5 text-callout" onClick={records.readMore}>
        {t('加载更多')}
      </Button>
    )
  }
  return <p className="h-5 text-caption text-faint-foreground">{t('已显示全部 {0} 条结果', records.hits.length)}</p>
}

function step(top: number): number {
  return Math.floor(top / STEP) * STEP
}
