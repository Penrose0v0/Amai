/**
 * 社交分类的内容：人物名片，然后是"待整理"——合并建议、还没有关联到人物的记忆。
 *
 * 人物是这一页的主角，需要整理的内容排在后面，不抢位置。
 */
import { useQuery } from '@tanstack/react-query'
import { Inbox } from 'lucide-react'
import { Card, CardHeader } from '@/components/card'
import { GroupHeading, MinorHeading } from '@/components/layout'
import { DisclosureLine } from '@/components/list'
import { InlineError } from '@/components/states'
import { PeopleService, PersonMergeStatus, type PersonOverview } from '@/gen/amai/v1/people_pb'
import type { MemoryRecord } from '@/gen/amai/v1/records_pb'
import { t } from '@/lib/i18n'
import { rpcQuery } from '@/lib/rpc'
import { useBoard } from '../board'
import { memoryCount } from '../labels'
import { useCollapse } from '../memory-section'
import { sections } from '../organizer'
import { GroupedMemories } from './grouped-memories'
import { IdentifyPeople, useIdentification } from './identify-people'
import { MergeSuggestion, suggestionsAmong } from './merge-suggestion'
import { PersonCard, PersonGrid } from './person-card'
import { personErrorText } from './person-errors'
import { overviewCaption, peopleCount } from './person-text'
import type { PeopleSectionProps } from './types'

export function PeopleSection({ people, memories }: PeopleSectionProps) {
  return (
    <div className="flex flex-col gap-[26px]">
      <People people={people} />
      <Pending people={people} memories={memories} />
    </div>
  )
}

/** 收起时显示的名片数。 */
const PREVIEW = 18

function People({ people }: { people: readonly PersonOverview[] }) {
  const { isExpanded, toggle } = useBoard()
  // 只多出两三位时直接全部列出：为了藏它们而多一个按钮不值得。
  const collapsible = people.length > PREVIEW + 3
  const expanded = isExpanded('people')
  const shown = collapsible && !expanded ? people.slice(0, PREVIEW) : people
  return (
    <section className="flex flex-col gap-2.5">
      <GroupHeading title={t('人物')} detail={people.length > 0 ? peopleCount(people.length) : undefined} />
      {people.length === 0 ? (
        <Card className="p-4 text-callout text-muted-foreground">{t('还没有人物档案。Amai 整理记忆时会记下其中提到的人；你也可以用右上角的“+”自己新建。')}</Card>
      ) : (
        <PersonGrid>
          {shown.map((entry) => (entry.person ? <PersonCard key={entry.person.id} person={entry.person} caption={overviewCaption(entry)} /> : null))}
        </PersonGrid>
      )}
      {collapsible ? (
        <DisclosureLine className="self-start" expanded={expanded} onClick={() => toggle('people')}>
          {expanded ? t('收起') : t('显示全部 {0} 位', people.length)}
        </DisclosureLine>
      ) : null}
    </section>
  )
}

function Pending({ people, memories }: PeopleSectionProps) {
  const proposals = useQuery(rpcQuery(PeopleService.method.listPersonMerges, { statuses: [PersonMergeStatus.PROPOSED] }))
  const links = useQuery(rpcQuery(PeopleService.method.listPersonLinks, {}))
  const identification = useIdentification()
  const suggestions = suggestionsAmong(people, proposals.data?.merges ?? [])
  const linked = links.data?.links
  const unlinked = linked ? memories.filter(({ id }) => !linked[id]?.personIds.length) : []
  const failed = [proposals, links].filter(({ isLoadingError }) => isLoadingError)
  // 正在识别、或者刚得出结果时，就算没有剩下未关联的记忆也要显示：那正是用户在等的。
  const showsUnlinked = unlinked.length > 0 || identification.run !== undefined
  if (suggestions.length === 0 && failed.length === 0 && !showsUnlinked) return null
  return (
    <section className="flex flex-col gap-2.5">
      {people.length > 0 ? <MinorHeading>{t('待整理')}</MinorHeading> : null}
      {failed[0] ? <InlineError className="px-1" error={personErrorText(failed[0].error)} onRetry={() => failed.forEach(({ refetch }) => void refetch())} /> : null}
      {suggestions.map((suggestion) => (
        <MergeSuggestion key={String(suggestion.id)} suggestion={suggestion} />
      ))}
      {showsUnlinked ? <UnlinkedMemories memories={unlinked} secondary={people.length > 0} identification={identification} /> : null}
    </section>
  )
}

interface UnlinkedMemoriesProps {
  memories: readonly MemoryRecord[]
  /** 有人物时这里是次要的内容，先少显示几条；没有人物时它就是这一页的主要内容。 */
  secondary: boolean
  identification: ReturnType<typeof useIdentification>
}

/** 没有关联到任何人的社交记忆。一条都不能少：按人物排列之后，它们在别处看不到。 */
function UnlinkedMemories({ memories, secondary, identification }: UnlinkedMemoriesProps) {
  const ordered = sections(memories, 'social').flatMap((group) => group.memories)
  const preview = secondary ? 5 : 20
  const { shown, line } = useCollapse(ordered, { key: 'unlinked', preview, limit: preview + 1 })
  return (
    <Card>
      <CardHeader title={t('尚未关联人物')} icon={Inbox} detail={memories.length > 0 ? memoryCount(memories.length) : undefined} />
      <IdentifyPeople {...identification} unlinked={memories.map(({ id }) => id)} />
      <GroupedMemories groups={sections(shown, 'social')} untitled={t('其他')} />
      {line}
    </Card>
  )
}
