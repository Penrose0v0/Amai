/** "合并其他人物…"：先在其他人物里选出另一份档案，再决定合并之后用哪个名称。 */
import { useMutation, useQuery } from '@tanstack/react-query'
import { useRef, useState, type KeyboardEvent } from 'react'
import { SelectableRow } from '@/components/list'
import { InlineError, LoadingState } from '@/components/states'
import { Button } from '@/components/ui/button'
import { Dialog, DialogContent } from '@/components/ui/dialog'
import { Spinner } from '@/components/ui/feedback'
import { Input } from '@/components/ui/input'
import { PeopleService } from '@/gen/amai/v1/people_pb'
import type { PersonRecord } from '@/gen/amai/v1/records_pb'
import { t } from '@/lib/i18n'
import { isComposing } from '@/lib/platform'
import { rpcMutation, rpcQuery } from '@/lib/rpc'
import { useBoard } from '../board'
import { KeptNameChoice, mergeExplanation } from './kept-name'
import { personErrorText } from './person-errors'
import { candidateDetail, filterPeople } from './person-text'

/** 挂载时就是打开的。合并之后页面跟到保留下来的那一份上。 */
export function MergePicker({ person, onClose }: { person: PersonRecord; onClose: () => void }) {
  const { openPerson } = useBoard()
  const [query, setQuery] = useState('')
  const [target, setTarget] = useState<PersonRecord>()
  const [keptId, setKeptId] = useState(person.id)
  const merge = useMutation({
    ...rpcMutation(PeopleService.method.mergePeople),
    onSuccess: () => {
      onClose()
      if (keptId !== person.id) openPerson(keptId)
    },
  })
  const choose = (other: PersonRecord | undefined) => {
    setTarget(other)
    setKeptId(person.id)
    merge.reset()
  }
  return (
    <Dialog open onOpenChange={onClose}>
      <DialogContent
        title={t('合并其他人物')}
        className="w-[480px]"
        locked={merge.isPending}
        footer={
          <>
            {target ? (
              <Button size="medium" className="mr-auto windows:order-last" disabled={merge.isPending} onClick={() => choose(undefined)}>
                {t('重新选择')}
              </Button>
            ) : null}
            <Button size="medium" disabled={merge.isPending} onClick={onClose}>
              {t('取消')}
            </Button>
            {target ? (
              <Button
                size="medium"
                variant="primary"
                autoFocus
                disabled={merge.isPending}
                onClick={() => merge.mutate({ keepingId: keptId, mergingId: keptId === person.id ? target.id : person.id })}
              >
                {merge.isPending ? <Spinner className="icon-13" /> : null}
                {t('合并')}
              </Button>
            ) : null}
          </>
        }
      >
        {target ? (
          <div className="flex flex-col gap-3 wrap-anywhere">
            <p>{t('把「{0}」和「{1}」合并为一个人。', person.displayName, target.displayName)}</p>
            <KeptNameChoice people={[person, target]} keptId={keptId} onChange={setKeptId} disabled={merge.isPending} />
            <p className="text-callout text-muted-foreground">{mergeExplanation()}</p>
            {merge.error ? <InlineError error={personErrorText(merge.error)} /> : null}
          </div>
        ) : (
          <Candidates person={person} query={query} onQueryChange={setQuery} onChoose={choose} />
        )}
      </DialogContent>
    </Dialog>
  )
}

interface CandidatesProps {
  person: PersonRecord
  query: string
  onQueryChange: (query: string) => void
  onChoose: (person: PersonRecord) => void
}

function Candidates({ person, query, onQueryChange, onChoose }: CandidatesProps) {
  const container = useRef<HTMLDivElement>(null)
  const overview = useQuery(rpcQuery(PeopleService.method.listPeopleOverview, {}))
  const others = overview.data?.people.filter((entry) => entry.person && entry.person.id !== person.id)
  const found = filterPeople(others ?? [], query)
  /** 上下方向键在筛选框与各行之间移动。 */
  const moveFocus = (event: KeyboardEvent<HTMLElement>) => {
    const step = event.key === 'ArrowDown' ? 1 : event.key === 'ArrowUp' ? -1 : 0
    if (step === 0 || isComposing(event.nativeEvent)) return
    const stops = [...(container.current?.querySelectorAll<HTMLElement>('input, button') ?? [])]
    const next = stops[stops.indexOf(event.currentTarget) + step]
    if (!next) return
    event.preventDefault()
    next.focus()
  }
  return (
    <div ref={container} className="flex flex-col gap-3">
      <p className="text-callout wrap-anywhere text-muted-foreground">{t('选出和「{0}」是同一个人的另一份档案。', person.displayName)}</p>
      <Input
        autoFocus
        aria-label={t('筛选')}
        placeholder={t('按名称、别名或信息筛选')}
        value={query}
        onChange={(event) => onQueryChange(event.target.value)}
        onKeyDown={moveFocus}
      />
      <div className="-mx-3 h-[280px] overflow-y-auto">
        {others ? null : overview.error ? (
          <InlineError className="px-3 py-2.5" error={personErrorText(overview.error)} onRetry={() => void overview.refetch()} />
        ) : (
          <LoadingState />
        )}
        {others && found.length === 0 ? <p className="px-3 py-2.5 text-callout text-muted-foreground">{others.length === 0 ? t('没有其他人物。') : t('没有符合的人物。')}</p> : null}
        <ul>
          {found.map(({ person: other }) =>
            other ? (
              <li key={other.id}>
                {/* 选中就进到下一步，这一行没有"已选"的状态。 */}
                <SelectableRow selected={false} aria-pressed={undefined} className="wrap-anywhere" onClick={() => onChoose(other)} onKeyDown={moveFocus}>
                  <span className="font-medium">{other.displayName}</span>
                  <span className="mt-0.5 line-clamp-2 text-callout text-muted-foreground empty:hidden">{candidateDetail(other)}</span>
                </SelectableRow>
              </li>
            ) : null,
          )}
        </ul>
      </div>
    </div>
  )
}
