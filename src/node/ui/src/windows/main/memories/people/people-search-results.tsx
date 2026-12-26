import { useQuery } from '@tanstack/react-query'
import { MinorHeading } from '@/components/layout'
import { PeopleService } from '@/gen/amai/v1/people_pb'
import { t } from '@/lib/i18n'
import { rpcQuery } from '@/lib/rpc'
import { PersonCard, PersonGrid } from './person-card'
import { overviewCaption } from './person-text'
import type { PeopleSearchResultsProps } from './types'

/** 检索结果里只有档案本身；关联了多少条记忆从人物列表里取，没有读到时先不写。 */
export function PeopleSearchResults({ people }: PeopleSearchResultsProps) {
  const overview = useQuery(rpcQuery(PeopleService.method.listPeopleOverview, {}))
  if (people.length === 0) return null
  const captions = new Map(overview.data?.people.map((entry) => [entry.person?.id, overviewCaption(entry)]))
  return (
    <section className="flex flex-col gap-2.5">
      <MinorHeading>{people.length === 1 ? t('找到 1 位人物') : t('找到 {0} 位人物', people.length)}</MinorHeading>
      <PersonGrid>
        {people.map((person) => (
          <PersonCard key={person.id} person={person} caption={captions.get(person.id)} />
        ))}
      </PersonGrid>
    </section>
  )
}
