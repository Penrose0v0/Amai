/** 一个分类的内容，或搜索的结果：读取、读取的各种状态与排版。 */
import type { MessageInitShape } from '@bufbuild/protobuf'
import { useInfiniteQuery, useQuery } from '@tanstack/react-query'
import { Search } from 'lucide-react'
import { useEffect, type ReactNode } from 'react'
import { PageScroll } from '@/components/layout'
import { EmptyState, ErrorState, InlineError, LoadingState } from '@/components/states'
import { Button } from '@/components/ui/button'
import { Spinner } from '@/components/ui/feedback'
import { MemoryOrder, MemoryService, type SearchMemoriesRequestSchema } from '@/gen/amai/v1/memory_pb'
import { NoteService } from '@/gen/amai/v1/note_pb'
import { PeopleService } from '@/gen/amai/v1/people_pb'
import { MemoryStatus, type MemoryRecord } from '@/gen/amai/v1/records_pb'
import { t } from '@/lib/i18n'
import { categoryName } from '@/lib/memory-categories'
import { rpcPagedQuery, rpcQuery } from '@/lib/rpc'
import { useBoardScroll } from './board-scroll'
import { CategoryLayout, NotesCard, SearchLayout } from './category-layouts'
import { categoryIcon, memoryErrorText } from './labels'
import { RetiredMemories } from './memory-section'
import { PeopleSearchResults, PeopleSection } from './people'

const PAGE_SIZE = 200
/**
 * 社交分类一次读完：没有关联到任何人的要从全部社交记忆里分出来，不能只看第一页。多到这个数时不再自动往下读，仍然可以"加载更多"。
 */
const SOCIAL_LIMIT = 2000
const SOCIAL_PAGE_SIZE = 500
const RETIRED_LIMIT = 100

interface MemoryListProps {
  category: string
  /** 空字符串是按分类浏览。 */
  keywords: string
  onCreate: () => void
  onCreatePerson: () => void
}

/** 换分类、换关键词时要重新挂载（给它不同的 `key`），滚动的位置才会回到顶部。 */
export function MemoryList({ category, keywords, ...actions }: MemoryListProps) {
  const { scroller, width } = useBoardScroll()
  return (
    <PageScroll ref={scroller} contentClassName="flex flex-col gap-3.5">
      {keywords ? <SearchResults keywords={keywords} category={category} /> : <CategoryContent category={category} width={width} {...actions} />}
    </PageScroll>
  )
}

function CategoryContent({ category, width, onCreate, onCreatePerson }: Omit<MemoryListProps, 'keywords'> & { width: number }) {
  const social = category === 'social'
  const active = useMemories({ categories: [category], pageSize: social ? SOCIAL_PAGE_SIZE : PAGE_SIZE })
  const retired = useQuery(
    rpcQuery(MemoryService.method.searchMemories, {
      categories: [category],
      statuses: [MemoryStatus.RETIRED],
      order: MemoryOrder.RECENTLY_UPDATED,
      pageSize: RETIRED_LIMIT,
    }),
  )
  const notes = useQuery(rpcQuery(NoteService.method.listNotes, { scope: { scope: { case: 'category', value: category } } }))
  const people = useQuery({ ...rpcQuery(PeopleService.method.listPeopleOverview, {}), enabled: social })

  const { hasNextPage, isFetchingNextPage, isFetchNextPageError, fetchNextPage } = active.query
  const pages = active.query.data?.pages.length
  const incomplete = social && hasNextPage && active.memories.length < SOCIAL_LIMIT
  useEffect(() => {
    if (incomplete && !isFetchingNextPage && !isFetchNextPageError) void fetchNextPage()
    // 一页读得很快时，"正在读"可能一次都没有画出来：要按页数再往下读，否则停在第二页。
  }, [incomplete, pages, isFetchingNextPage, isFetchNextPageError, fetchNextPage])

  return (
    // 人物在别的分类里不读，但详情会读同一份：它在读取、读不出来，都与这里无关。
    <Loaded queries={[active.query, retired, notes, ...(social ? [people] : [])]} incomplete={incomplete}>
      {() => {
        const [history, written, known] = [retired.data?.memories ?? [], notes.data?.notes ?? [], people.data?.people ?? []]
        if (active.memories.length === 0 && history.length === 0 && written.length === 0 && known.length === 0) {
          return social ? (
            <EmptyState icon={categoryIcon(category)} title={t('还没有人物，也没有社交记忆')} description={t('Amai 整理记忆时会记下你提到的人，并把和他们有关的记忆归在一起。你也可以自己新建。')}>
              <Button onClick={onCreatePerson}>{t('新建人物')}</Button>
              <Button onClick={onCreate}>{t('新建记忆')}</Button>
            </EmptyState>
          ) : (
            <EmptyState
              icon={categoryIcon(category)}
              title={t('「{0}」里还没有记忆', categoryName(category))}
              description={t('Amai 会从你的活动里了解你，把值得长期记住的内容整理在这里。你也可以自己写一条。')}
            >
              <Button onClick={onCreate}>{t('新建记忆')}</Button>
            </EmptyState>
          )
        }
        return (
          <>
            <NotesCard notes={written} />
            {social ? <PeopleSection people={known} memories={active.memories} /> : <CategoryLayout category={category} memories={active.memories} width={width} />}
            <RetiredMemories memories={history} />
            <MoreMemories query={active.query} />
          </>
        )
      }}
    </Loaded>
  )
}

/** 不限分类，人物也一样：在哪个分类里搜都找得到。 */
function SearchResults({ keywords, category }: { keywords: string; category: string }) {
  const found = useMemories({ keywords, pageSize: PAGE_SIZE })
  const people = useQuery(rpcQuery(PeopleService.method.searchPeople, { keywords, pageSize: 50 }))
  return (
    <Loaded queries={[found.query, people]}>
      {() => {
        const matches = people.data?.people ?? []
        if (found.memories.length === 0 && matches.length === 0) {
          return <EmptyState icon={Search} title={t('没有找到符合条件的人物或记忆')} description={t('可以换一个关键词。')} />
        }
        return (
          <>
            {matches.length > 0 ? <PeopleSearchResults people={matches} /> : null}
            <SearchLayout memories={found.memories} current={category} />
            <MoreMemories query={found.query} />
          </>
        )
      }}
    </Loaded>
  )
}

/** 一页一页地读有效的记忆。 */
function useMemories(request: Omit<MessageInitShape<typeof SearchMemoriesRequestSchema>, 'pageToken' | 'statuses' | '$typeName' | '$unknown'>) {
  const query = useInfiniteQuery(
    rpcPagedQuery(
      MemoryService.method.searchMemories,
      (pageToken) => ({ ...request, statuses: [MemoryStatus.ACTIVE], pageToken }),
      (page) => page.nextPageToken,
    ),
  )
  // 读下一页之前列表变了的话，同一条可能在两页里各出现一次。
  const memories = new Map<string, MemoryRecord>()
  for (const page of query.data?.pages ?? []) for (const memory of page.memories) memories.set(memory.id, memory)
  return { query, memories: [...memories.values()] }
}

interface Loading {
  data: unknown
  error: unknown
  isLoading: boolean
  /** 只是下一页没有读到：已经读出来的都还在，说明放在列表的末尾。 */
  isFetchNextPageError?: boolean
  refetch: () => Promise<unknown>
}

/**
 * 几个查询合成一页。有一个从来没有读出来就整页算失败：少了一部分的页面会让人以为那一部分没有内容。
 * 已经读出来过的，之后刷新失败时留着，在上面说明。
 */
function Loaded({ queries, incomplete = false, children }: { queries: readonly Loading[]; incomplete?: boolean; children: () => ReactNode }) {
  const failed = queries.filter((query) => query.error)
  const retry = () => {
    for (const query of failed) void query.refetch()
  }
  const missing = failed.find((query) => query.data === undefined || incomplete)
  if (missing) return <ErrorState title={t('无法读取记忆')} error={memoryErrorText(missing.error)} onRetry={retry} />
  if (incomplete || queries.some((query) => query.isLoading)) return <LoadingState />
  const outdated = failed.find((query) => !query.isFetchNextPageError)
  return (
    <>
      {outdated ? <InlineError error={memoryErrorText(outdated.error)} onRetry={retry} className="px-1" /> : null}
      {children()}
    </>
  )
}

function MoreMemories({ query }: { query: ReturnType<typeof useMemories>['query'] }) {
  if (query.isFetchingNextPage) return <Spinner className="mx-auto" aria-label={t('正在读取…')} />
  if (query.isFetchNextPageError) return <InlineError error={memoryErrorText(query.error)} onRetry={() => void query.fetchNextPage()} className="px-1" />
  if (!query.hasNextPage) return null
  return (
    <Button variant="link" size="inline" className="self-start px-1 text-callout" onClick={() => void query.fetchNextPage()}>
      {t('加载更多')}
    </Button>
  )
}
