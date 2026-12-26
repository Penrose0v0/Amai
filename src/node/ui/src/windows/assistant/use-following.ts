import { useCallback, useLayoutEffect, useRef, useState } from 'react'

/** 往下翻到离底部这么近（像素）时，当作回到了底部。 */
const NEAR = 24

/**
 * 新的内容到来时停在最下面。用户往上翻了就不再动，翻回底部（或点"回到最新"）之后接着跟。
 *
 * 只看滚动的方向，不看离底部多远：用触控板慢慢往上翻时每次只有几个像素，按距离判断的话会一直被拉回去。
 */
export function useFollowing() {
  const viewport = useRef<HTMLDivElement>(null)
  const content = useRef<HTMLDivElement>(null)
  const follows = useRef(true)
  const previous = useRef(0)
  const [isAway, setIsAway] = useState(false)

  const follow = useCallback(() => {
    const element = viewport.current
    if (!element) return
    follows.current = true
    element.scrollTop = element.scrollHeight
    previous.current = element.scrollTop
  }, [])

  // 内容变高（新的文字、排好版的公式）与窗口变矮都要重新贴住底部。
  useLayoutEffect(() => {
    const observer = new ResizeObserver(() => {
      if (follows.current) follow()
    })
    for (const { current } of [viewport, content]) if (current) observer.observe(current)
    return () => observer.disconnect()
  }, [follow])

  const onScroll = () => {
    const element = viewport.current
    if (!element) return
    const { scrollTop } = element
    const distance = element.scrollHeight - element.clientHeight - scrollTop
    // 内容变短时位置也会变小，但那时正好在底部。
    if (distance <= 1) follows.current = true
    else if (scrollTop < previous.current) follows.current = false
    else if (scrollTop > previous.current && distance < NEAR) follows.current = true
    previous.current = scrollTop
    setIsAway(!follows.current)
  }

  return { viewport, content, onScroll, follow, isAway }
}
