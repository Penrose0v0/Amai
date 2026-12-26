/**
 * 「记忆」页里的滚动区域（分类的内容、人物页）与选中的那一行。
 *
 * 各种行（memory-row.tsx、财务的余额）都带着 `data-memory-id`：页面上的先后就是方向键走的先后。
 */
import { useEffectEvent, useLayoutEffect, useRef, useState, type RefObject } from 'react'
import { flushSync } from 'react-dom'
import { LAYOUT } from '@/components/layout'
import { useBoard } from './board'

export function memoryRows(area: HTMLElement): HTMLElement[] {
  return [...area.querySelectorAll<HTMLElement>('[data-memory-id]')]
}

function findRow(area: HTMLElement, id: string | undefined): HTMLElement | undefined {
  return memoryRows(area).find((row) => row.dataset.memoryId === id)
}

/** 一行刚被选中，或带着选中的状态出现（从别处跳来、内容刚读出来）时，滚到看得见的地方。已经看得见时不动。 */
export function useRevealed<Row extends HTMLElement>(selected: boolean): RefObject<Row | null> {
  const row = useRef<Row>(null)
  // 页面重新显示时 effect 会再跑一次：那时要留在原来的位置，不回到选中的那一行。
  const revealed = useRef(false)
  useLayoutEffect(() => {
    if (selected && !revealed.current) row.current?.scrollIntoView({ block: 'nearest' })
    revealed.current = selected
  }, [selected])
  return row
}

/**
 *   const { scroller, width } = useBoardScroll()
 *   return <PageScroll ref={scroller}>…</PageScroll>
 *
 * 内容区的宽度变化时（打开、关上、拖宽详情，改变窗口的大小），选中的行停在原来的位置：上面的内容重新折行之后高度不同，
 * 不处理的话刚点的那一行会移开，甚至移出屏幕。WebKit 没有自动的滚动锚定。
 *
 * 卡片在一栏与两栏之间变化时行会重建，详情关上时里面的按钮会消失：原来在那里的焦点还给这一行。
 *
 * `width` 是内容去掉边距之后的宽度。
 */
export function useBoardScroll(): { scroller: RefObject<HTMLDivElement | null>; width: number } {
  const { selectedId } = useBoard()
  const scroller = useRef<HTMLDivElement>(null)
  /** 选中的（或刚取消选中的）那一行，以及它离滚动区域上缘的距离；用户把它滚到看不见的地方时没有距离。 */
  const anchor = useRef<{ id: string; top?: number }>(undefined)
  const [width, setWidth] = useState<number>(LAYOUT.boardWidth)

  const offset = (row: HTMLElement) => row.getBoundingClientRect().top - scroller.current!.getBoundingClientRect().top
  const locate = useEffectEvent((id: string) => {
    const row = findRow(scroller.current!, id)
    const top = row && offset(row)
    const visible = top !== undefined && top + row!.offsetHeight > 0 && top < scroller.current!.clientHeight
    anchor.current = visible ? { id, top } : { id }
  })
  const keepInPlace = useEffectEvent(() => {
    const row = findRow(scroller.current!, anchor.current?.id)
    if (row && anchor.current?.top !== undefined) scroller.current!.scrollTop += offset(row) - anchor.current.top
  })
  const onResize = useEffectEvent((next: number) => {
    if (next !== width) {
      const focused = document.activeElement?.closest<HTMLElement>('[data-memory-id]')
      flushSync(() => setWidth(next))
      if (focused && !focused.isConnected) findRow(scroller.current!, focused.dataset.memoryId)?.focus({ preventScroll: true })
      keepInPlace()
    }
    if (anchor.current) locate(anchor.current.id)
  })

  useLayoutEffect(() => {
    if (selectedId === undefined) {
      const last = document.activeElement === document.body ? anchor.current?.id : undefined
      if (last !== undefined) findRow(scroller.current!, last)?.focus({ preventScroll: true })
      return
    }
    if (anchor.current?.id === selectedId) keepInPlace()
    findRow(scroller.current!, selectedId)?.scrollIntoView({ block: 'nearest' })
    locate(selectedId)
  }, [selectedId])

  useLayoutEffect(() => {
    const element = scroller.current!
    const observer = new ResizeObserver(([entry]) => {
      // 页面隐藏时宽度是 0。
      if (entry && entry.contentRect.width > 0) onResize(entry.contentRect.width)
    })
    observer.observe(element.firstElementChild!)
    const onScroll = () => {
      if (anchor.current) locate(anchor.current.id)
    }
    // 点一行会打开详情、让内容变窄：在这之前记下它在哪里。
    const onClick = ({ target }: MouseEvent) => {
      const id = target instanceof Element ? target.closest<HTMLElement>('[data-memory-id]')?.dataset.memoryId : undefined
      if (id !== undefined) locate(id)
    }
    element.addEventListener('scroll', onScroll, { passive: true })
    element.addEventListener('click', onClick, { capture: true })
    return () => {
      observer.disconnect()
      element.removeEventListener('scroll', onScroll)
      element.removeEventListener('click', onClick, { capture: true })
    }
  }, [])

  return { scroller, width }
}
