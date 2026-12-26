/**
 * 一个人的页面。最上面是名片；宽度够时基本信息在左侧一栏，右边是与这个人有关的记忆，按性质分成几张卡片；
 * 最后是档案本身的记录。每一部分只在有内容时出现。
 */
import { useQuery, useQueryClient } from '@tanstack/react-query'
import { Briefcase, ChevronLeft, IdCard, Layers, UserX } from 'lucide-react'
import { useEffect, useEffectEvent, useRef, useState, type RefObject } from 'react'
import { Card, CardHeader } from '@/components/card'
import { PageBar, PageScroll } from '@/components/layout'
import { EmptyState, ErrorState, InlineError, LoadingState } from '@/components/states'
import { Button } from '@/components/ui/button'
import { Tooltip } from '@/components/ui/feedback'
import { PeopleService } from '@/gen/amai/v1/people_pb'
import type { MemoryRecord, PersonRecord } from '@/gen/amai/v1/records_pb'
import { isNotFound } from '@/lib/errors'
import { t } from '@/lib/i18n'
import { rpcQuery } from '@/lib/rpc'
import { cn } from '@/lib/utils'
import { useBoard } from '../board'
import { useBoardScroll } from '../board-scroll'
import { MemorySection, RetiredMemories } from '../memory-section'
import { sectionIcon } from '../organizer'
import { GroupedMemories } from './grouped-memories'
import { personErrorText } from './person-errors'
import { PersonHeader } from './person-header'
import { PersonRecords } from './person-records'
import { personSections } from './person-sections'
import { attributeRows } from './person-text'
import type { PersonInspectorProps } from './types'
import { UnlinkMemory } from './unlink-memory'

export function PersonInspector({ personId, onClose }: PersonInspectorProps) {
  const { scroller } = useBoardScroll()
  useEntryFocus(scroller)
  const lookup = useQuery(rpcQuery(PeopleService.method.getPerson, { id: personId }))
  const person = lookup.data?.person
  useFollowMerge(personId, person)
  return (
    <>
      {/* 固定在内容上方，页面滚到哪里都能回去。 */}
      <PageBar className="pt-1.5">
        <Tooltip content={t('回到人物列表')}>
          <Button variant="ghost" className="px-3 text-muted-foreground" aria-label={t('回到人物列表')} onClick={onClose}>
            <ChevronLeft className="icon-12" strokeWidth={2.5} aria-hidden />
            {t('人物')}
          </Button>
        </Tooltip>
      </PageBar>
      <PageScroll
        ref={scroller}
        // 能获得焦点只是为了打开时把焦点放到这里：之后方向键滚动这一页，Tab 到第一个按钮。
        tabIndex={-1}
        role="region"
        aria-label={person?.displayName ?? t('人物')}
        className="focus-visible:outline-none"
        contentClassName="pt-2.5"
      >
        {isNotFound(lookup.error) ? (
          <EmptyState icon={UserX} title={t('这一条已经不存在，可能刚被删除。')}>
            <Button onClick={onClose}>{t('回到人物列表')}</Button>
          </EmptyState>
        ) : person ? (
          <Profile person={person} onDeleted={onClose} />
        ) : lookup.error ? (
          <ErrorState title={t('无法读取这份档案')} error={personErrorText(lookup.error)} onRetry={() => void lookup.refetch()} />
        ) : (
          <LoadingState />
        )}
      </PageScroll>
    </>
  )
}

/** 打开时把焦点放到内容上，关闭之后还给打开它的那张名片：用键盘的人不必从头找起。 */
function useEntryFocus(regionRef: RefObject<HTMLElement | null>): void {
  const [origin] = useState(() => document.activeElement)
  const entered = useRef(false)
  useEffect(() => {
    const region = regionRef.current
    // 去别的页面再回来时也会走到这里：那时焦点归用户刚用过的控件。
    if (!entered.current) region?.focus({ preventScroll: true })
    entered.current = true
    return () => {
      // 名片这时还被盖住，等它重新显示出来。只是被隐藏时（切换页面）内容还在，不用管。
      setTimeout(() => {
        if (region?.isConnected || document.activeElement !== document.body) return
        if (origin instanceof HTMLElement) origin.focus({ preventScroll: true })
      })
    }
  }, [regionRef, origin])
}

/**
 * 按已经并入别处的标识打开、或者正在看的时候被并走：读到的是保留下来的那一份，从此看的就是它。
 * 不换过去的话，之后撤销那次合并时页面会跳回被并入的那一份。
 */
function useFollowMerge(personId: string, person: PersonRecord | undefined): void {
  const { openPerson } = useBoard()
  const client = useQueryClient()
  const follow = useEffectEvent((kept: PersonRecord) => {
    client.setQueryData(rpcQuery(PeopleService.method.getPerson, { id: kept.id }).queryKey, client.getQueryData(rpcQuery(PeopleService.method.getPerson, { id: personId }).queryKey))
    openPerson(kept.id)
  })
  useEffect(() => {
    if (person && person.id !== personId) follow(person)
  }, [personId, person])
}

function Profile({ person, onDeleted }: { person: PersonRecord; onDeleted: () => void }) {
  const memories = useQuery(rpcQuery(PeopleService.method.listPersonMemories, { personId: person.id }))
  const attributes = attributeRows(person.attributes)
  const linked = memories.data?.memories
  useClosesWhenUnlinked(linked)
  return (
    <div className="flex flex-col gap-3.5">
      <PersonHeader person={person} memoryCount={linked?.length} onDeleted={onDeleted} />
      <div className={cn('grid grid-cols-[minmax(0,1fr)] items-start gap-3.5', attributes.length > 0 && '@min-[724px]:grid-cols-[250px_minmax(0,1fr)]')}>
        {attributes.length > 0 ? <Basics rows={attributes} /> : null}
        <div className="flex min-w-0 flex-col gap-3.5">
          {linked ? (
            <PersonMemories person={person} memories={linked} />
          ) : memories.error ? (
            <InlineError className="px-1" error={personErrorText(memories.error)} onRetry={() => void memories.refetch()} />
          ) : (
            <LoadingState />
          )}
          <PersonRecords person={person} />
        </div>
      </div>
    </div>
  )
}

/** 详情开着的那条记忆不再与这个人有关时，把详情也收起：它已经不在这一页上了。 */
function useClosesWhenUnlinked(memories: readonly MemoryRecord[] | undefined): void {
  const { selectedId, select } = useBoard()
  const shown = useRef<ReadonlySet<string>>(new Set())
  const check = useEffectEvent((ids: ReadonlySet<string>) => {
    if (selectedId && shown.current.has(selectedId) && !ids.has(selectedId)) select(undefined)
  })
  useEffect(() => {
    if (!memories) return
    const ids = new Set(memories.map(({ id }) => id))
    check(ids)
    shown.current = ids
  }, [memories])
}

/** 名称在左、内容在右；在左侧一栏里或很窄时，名称排到内容上面。 */
function Basics({ rows }: { rows: ReturnType<typeof attributeRows> }) {
  return (
    <Card>
      <CardHeader title={t('基本信息')} icon={IdCard} />
      <dl className="flex flex-col gap-[11px] px-2.5 pt-1 pb-2.5 @min-[496px]:@max-[724px]:gap-2">
        {rows.map(({ key, label, value }) => (
          <div key={key} className="flex flex-col gap-0.5 @min-[496px]:@max-[724px]:flex-row @min-[496px]:@max-[724px]:items-baseline @min-[496px]:@max-[724px]:gap-2">
            <dt className="shrink-0 text-caption wrap-anywhere text-muted-foreground @min-[496px]:@max-[724px]:w-24 @min-[496px]:@max-[724px]:text-body">{label}</dt>
            <dd className="min-w-0 leading-normal wrap-anywhere whitespace-pre-line select-text">{value}</dd>
          </div>
        ))}
      </dl>
    </Card>
  )
}

/** 一个人的记忆可能有几百条：一张卡片里先显示前面的一部分。 */
const PREVIEW = { preview: 30, limit: 40 }

function PersonMemories({ person, memories }: { person: PersonRecord; memories: readonly MemoryRecord[] }) {
  const [unlinking, setUnlinking] = useState<MemoryRecord>()
  if (memories.length === 0) {
    return <Card className="p-4 text-callout text-muted-foreground">{t('还没有关联的记忆。打开任意一条记忆，可以在详情的“相关人物”里把它关联到这个人。')}</Card>
  }
  const { social, projects, other, retired } = personSections(memories)
  const collapse = (key: string) => ({ key: `${person.id}:${key}`, ...PREVIEW })
  return (
    <>
      {social.map((group) => (
        <MemorySection
          key={group.id}
          title={group.key === 'relationships' ? t('与你的关系') : group.title}
          icon={sectionIcon('social', group.key)}
          memories={group.memories}
          collapse={collapse(group.id)}
          onUnlink={setUnlinking}
        />
      ))}
      {projects.length > 0 ? (
        <Card>
          <CardHeader title={t('相关项目')} icon={Briefcase} />
          <GroupedMemories groups={projects} untitled={t('未归入项目')} onUnlink={setUnlinking} />
        </Card>
      ) : null}
      {other.length > 0 ? <MemorySection title={t('其他关联记忆')} icon={Layers} memories={other} caption="location" collapse={collapse('other')} onUnlink={setUnlinking} /> : null}
      <RetiredMemories memories={retired} collapseKey={`${person.id}:retired`} caption="location" onUnlink={setUnlinking} />
      {unlinking ? <UnlinkMemory person={person} memory={unlinking} onClose={() => setUnlinking(undefined)} /> : null}
    </>
  )
}
