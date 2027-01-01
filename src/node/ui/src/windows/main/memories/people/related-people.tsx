/** 记忆详情里的"相关人物"：列出、打开、解除关联，或关联已有的人、新建一个。 */
import { useMutation, useQuery } from '@tanstack/react-query'
import { Plus, X } from 'lucide-react'
import { useState } from 'react'
import { InspectorSection } from '@/components/inspector'
import { InlineError } from '@/components/states'
import { Button } from '@/components/ui/button'
import { Tooltip } from '@/components/ui/feedback'
import { Menu, MenuContent, MenuItem, MenuSeparator, MenuTrigger } from '@/components/ui/menu'
import { PeopleService } from '@/gen/amai/v1/people_pb'
import type { PersonRecord } from '@/gen/amai/v1/records_pb'
import { t } from '@/lib/i18n'
import { rpcMutation, rpcQuery } from '@/lib/rpc'
import { useBoard } from '../board'
import { Monogram } from './monogram'
import { PersonEditor } from './person-editor'
import { personErrorText } from './person-errors'
import { personSubtitle, personTitle } from './person-text'
import type { RelatedPeopleProps } from './types'
import { UnlinkMemory } from './unlink-memory'

export function RelatedPeople({ memory }: RelatedPeopleProps) {
  const { openPerson } = useBoard()
  const [creating, setCreating] = useState(false)
  const [unlinking, setUnlinking] = useState<PersonRecord>()
  const linked = useQuery(rpcQuery(PeopleService.method.listLinkedPeople, { memoryIds: [memory.id] }))
  const overview = useQuery(rpcQuery(PeopleService.method.listPeopleOverview, {}))
  const link = useMutation(rpcMutation(PeopleService.method.linkPersonMemory))
  const people = linked.data && (linked.data.people[memory.id]?.people ?? [])
  const linkable = overview.data?.people.flatMap(({ person }) => (person && !people?.some(({ id }) => id === person.id) ? [person] : [])) ?? []
  return (
    <InspectorSection
      title={t('相关人物')}
      action={
        <Menu>
          <Tooltip content={t('添加人物')}>
            <MenuTrigger asChild>
              <Button variant="ghost" size="icon-small" className="-my-1 self-center" aria-label={t('添加人物')} disabled={!people || link.isPending}>
                <Plus className="icon-13" strokeWidth={2.5} aria-hidden />
              </Button>
            </MenuTrigger>
          </Tooltip>
          <MenuContent align="end" className="max-w-80">
            {linkable.map((person) => (
              <MenuItem key={person.id} onSelect={() => link.mutate({ personId: person.id, memoryId: memory.id })}>
                <span className="line-clamp-2 wrap-anywhere">{personTitle(person)}</span>
              </MenuItem>
            ))}
            {linkable.length > 0 ? <MenuSeparator /> : null}
            <MenuItem onSelect={() => setCreating(true)}>{t('新建人物…')}</MenuItem>
          </MenuContent>
        </Menu>
      }
    >
      {link.error ? <InlineError error={personErrorText(link.error)} /> : null}
      {/* 读不出来时要说明：当成没有关联，用户会再关联一遍。 */}
      {linked.error && !people ? <InlineError error={personErrorText(linked.error)} onRetry={() => void linked.refetch()} /> : null}
      {people?.length === 0 ? <p className="text-callout text-faint-foreground">{t('这条记忆还没有关联到人物。')}</p> : null}
      {people && people.length > 0 ? (
        <ul className="flex flex-col gap-1">
          {people.map((person) => (
            <li key={person.id} className="flex items-center gap-1.5">
              <Tooltip content={t('打开这个人的页面')}>
                <button type="button" className="-mx-1.5 flex min-w-0 flex-1 items-center gap-[9px] rounded-compact px-1.5 py-1 text-left hover:bg-accent" onClick={() => openPerson(person.id)}>
                  <Monogram name={person.displayName} size={26} />
                  <span className="flex min-w-0 flex-1 flex-col gap-px">
                    <span className="text-callout font-medium wrap-anywhere">{person.displayName} </span>
                    <span className="truncate text-caption text-muted-foreground empty:hidden">{personSubtitle(person)}</span>
                  </span>
                </button>
              </Tooltip>
              <Tooltip content={t('解除关联…')}>
                <Button variant="ghost" size="icon-small" className="text-faint-foreground" aria-label={`${t('解除关联…')} ${person.displayName}`} onClick={() => setUnlinking(person)}>
                  <X className="icon-11" strokeWidth={2.5} aria-hidden />
                </Button>
              </Tooltip>
            </li>
          ))}
        </ul>
      ) : null}
      {creating ? <PersonEditor memoryId={memory.id} onClose={() => setCreating(false)} /> : null}
      {unlinking ? <UnlinkMemory person={unlinking} memory={memory} onClose={() => setUnlinking(undefined)} /> : null}
    </InspectorSection>
  )
}
