/** 屏幕记录页的状态：筛选、检索与翻页、选中的是哪一条。 */
import { keepPreviousData, useInfiniteQuery } from '@tanstack/react-query'
import { useCallback, useEffect, useEffectEvent, useMemo, useState } from 'react'
import { ObservationService, type ObservationHit } from '@/gen/amai/v1/observation_pb'
import { call, scopeKey } from '@/lib/rpc'
import type { Destinations } from '../frame'
import { criteria, defaultFilter, searchRequest, type Criteria, type Filter } from './criteria'

const METHOD = ObservationService.method.searchObservations

/** 结果放了这么久之后，回到这一页时自动重新检索。 */
const STALE_AFTER = 60_000
/** 离开这一页之后，读过的结果再留这么久：在这之内回来，列表与滚动的位置都还在。 */
const KEEP_FOR = 30 * 60_000
/** 从证据跳来时，看那一刻前后各这么久。 */
const AROUND = 60_000

/** 一次检索。`sequence` 让条件与上一次相同的（点了刷新）也算新的一次。 */
interface Search {
  criteria: Criteria
  startedAt: number
  sequence: number
}

function begin(filter: Filter, keywords: string, previous?: Search): Search {
  const now = new Date()
  return { criteria: criteria(filter, keywords, now), startedAt: now.getTime(), sequence: (previous?.sequence ?? 0) + 1 }
}

export function useRecords(keywords: string) {
  const [filter, setFilter] = useState(() => defaultFilter(new Date()))
  const [search, setSearch] = useState(() => begin(filter, keywords))
  if (search.criteria.keywords !== keywords.trim()) setSearch(begin(filter, keywords, search))

  const results = useInfiniteQuery({
    // 键是这一次检索，不只是条件：点了刷新、换回看过的范围时都要重新读，不用上一次的结果。
    queryKey: [...scopeKey(METHOD), search],
    queryFn: ({ signal, pageParam }) => call(METHOD, searchRequest(search.criteria, pageParam), { signal }),
    initialPageParam: '',
    getNextPageParam: (page) => page.nextPageToken || undefined,
    // 新的结果到达之前先留着原来的，不闪一下空白。
    placeholderData: keepPreviousData,
    gcTime: KEEP_FOR,
  })
  const hits = useMemo(() => distinct(results.data?.pages.flatMap((page) => page.hits) ?? []), [results.data])
  // 下一页没有读到时，已有的结果照常显示；其他的失败不显示旧结果：它们可能已经被删除了。
  const failed = results.isError && !results.isFetchNextPageError
  const settled = !results.isPlaceholderData && results.data !== undefined

  // 正在显示的结果是哪一次检索的：新的结果到达之前，分组、标出的关键词与空状态的说明都按旧的那一次。
  const [shown, setShown] = useState(search)
  if (settled && shown !== search) setShown(search)

  /** 从证据跳来的那一条固定住：同样的内容连续出现时列表里只有最新的一次，要看的这一条可能不在其中，仍然要能看它的详情。 */
  const [selected, setSelected] = useState<{ id: string; pinned: boolean }>()
  const gone = settled && selected && !selected.pinned && !hits.some((hit) => hit.id === selected.id)
  if (selected && (failed || gone)) setSelected(undefined)

  const update = (change: Partial<Filter>) => {
    const next = { ...filter, ...change }
    setFilter(next)
    setSearch((previous) => begin(next, keywords, previous))
  }
  const refresh = () => update({})

  const refreshIfStale = useEffectEvent(() => {
    // "今天"截止到开始检索的那一刻，新的记录不会自己出现。正在看某一条时不动它。
    if (!selected && Date.now() - search.startedAt >= STALE_AFTER) refresh()
  })
  useEffect(() => {
    // 每次切回这一页都会再走到这里：先把原来的内容显示出来，再看要不要重新检索。
    const timer = setTimeout(refreshIfStale)
    return () => clearTimeout(timer)
  }, [])

  return {
    filter,
    update,
    refresh,
    /** 正在显示的结果用的条件。 */
    criteria: shown.criteria,
    sequence: shown.sequence,
    hits,
    /** 还没有任何结果可以显示。 */
    pending: results.isPending,
    /** 正在重新检索（不含读下一页）。 */
    searching: results.isFetching && !results.isFetchingNextPage,
    error: failed ? results.error : null,
    hasMore: results.hasNextPage,
    readingMore: results.isFetchingNextPage,
    readMoreError: results.isFetchNextPageError ? results.error : null,
    readMore: () => void results.fetchNextPage(),
    /** 可以自动读下一页。正在重新检索时不行：接着读下一页会打断它，已经删除的内容就留在列表里了。 */
    canReadMore: settled && results.hasNextPage && !results.isFetching && !results.isError,
    selection: selected?.id,
    select: useCallback((id: string | undefined) => setSelected(id === undefined ? undefined : { id, pinned: false }), []),
    toggle: useCallback((id: string) => setSelected((current) => (current?.id === id ? undefined : { id, pinned: false })), []),
    /** 从别的页面跳来。 */
    arrive: (to: Destinations['screen']) => {
      if ('observationId' in to) {
        setSelected({ id: to.observationId, pinned: true })
        update({ range: 'custom', from: new Date(to.at.getTime() - AROUND), to: new Date(to.at.getTime() + AROUND), app: '' })
      } else {
        update({ range: 'custom', from: to.from, to: to.to, app: '' })
      }
    },
  }
}

export type Records = ReturnType<typeof useRecords>

/** 翻页期间有别的设备补传更早的内容时，一条可能在两页里各出现一次。 */
function distinct(hits: readonly ObservationHit[]): ObservationHit[] {
  return [...new Map(hits.map((hit) => [hit.id, hit])).values()]
}
