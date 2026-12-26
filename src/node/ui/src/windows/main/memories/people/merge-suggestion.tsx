/** 待确认的合并建议：一条一张卡片。Amai 只提出，是不是同一个人由用户决定。 */
import { useMutation } from '@tanstack/react-query'
import { Merge } from 'lucide-react'
import { useState } from 'react'
import { Card } from '@/components/card'
import { InlineError } from '@/components/states'
import { Button } from '@/components/ui/button'
import { Tooltip } from '@/components/ui/feedback'
import { PeopleService, type PersonMergeRecord, type PersonOverview } from '@/gen/amai/v1/people_pb'
import type { PersonRecord } from '@/gen/amai/v1/records_pb'
import { t } from '@/lib/i18n'
import { rpcMutation } from '@/lib/rpc'
import { ConfirmWrite } from './confirm-write'
import { KeptNameChoice, mergeExplanation } from './kept-name'
import { personErrorText } from './person-errors'
import { nameKey, personSubtitle, personTitle } from './person-text'

export interface Suggestion {
  id: bigint
  /** 建议里保留的那份在前；用户确认时可以改成保留另一份。 */
  pair: readonly [PersonRecord, PersonRecord]
  reason: string | undefined
}

/** 两份档案都还在、而且确实是两份时，一条建议才有意义：其中一份可能已经被删除，或者已经并到别处。 */
export function suggestionsAmong(people: readonly PersonOverview[], proposals: readonly PersonMergeRecord[]): Suggestion[] {
  const byId = new Map(people.map(({ person }) => [person?.id, person]))
  return proposals.flatMap(({ id, keptId, mergedId, reason }) => {
    const [kept, merged] = [byId.get(keptId), byId.get(mergedId)]
    return kept && merged && kept !== merged ? [{ id, pair: [kept, merged] as const, reason }] : []
  })
}

export function MergeSuggestion({ suggestion }: { suggestion: Suggestion }) {
  const [asking, setAsking] = useState(false)
  const [merged, setMerged] = useState(false)
  const reject = useMutation(rpcMutation(PeopleService.method.rejectPersonMerge))
  // 决定之后这张卡片随变更通知消失；在那之前的一瞬间不能再按一次。
  const settled = merged || reject.isPending || reject.isSuccess
  const { id, pair, reason } = suggestion
  return (
    <Card className="flex gap-3 p-3.5">
      <Merge className="mt-[2px] icon-14 text-muted-foreground" aria-hidden />
      <div className="flex min-w-0 flex-col items-start gap-1 wrap-anywhere">
        <h4 className="font-medium">{t('「{0}」和「{1}」可能是同一个人', pair[0].displayName, pair[1].displayName)}</h4>
        {/* 名称相同或相近时，靠关系与机构分清说的是哪两份。 */}
        {pair.some(personSubtitle) ? <p className="text-callout text-muted-foreground">{pair.map(personTitle).join(' / ')}</p> : null}
        {reason ? <p className="text-callout text-muted-foreground">{reason}</p> : null}
        <div className="mt-1.5 flex flex-wrap gap-2">
          <Button disabled={settled} onClick={() => setAsking(true)}>
            {t('合并…')}
          </Button>
          <Tooltip content={t('这两份档案是不同的人。之后不会再提出这条建议。')}>
            <Button disabled={settled} onClick={() => reject.mutate({ mergeId: id })}>
              {t('不是同一个人')}
            </Button>
          </Tooltip>
        </div>
        {reject.error ? <InlineError className="mt-1" error={personErrorText(reject.error)} /> : null}
      </div>
      {asking ? <MergeConfirmation suggestion={suggestion} onClose={() => setAsking(false)} onDone={() => setMerged(true)} /> : null}
    </Card>
  )
}

function MergeConfirmation({ suggestion: { id, pair }, onClose, onDone }: { suggestion: Suggestion; onClose: () => void; onDone: () => void }) {
  const [first, second] = pair
  const [keptId, setKeptId] = useState(first.id)
  return (
    <ConfirmWrite
      title={t('把「{0}」和「{1}」合并为一个人？', first.displayName, second.displayName)}
      description={mergeExplanation()}
      confirmLabel={t('合并')}
      method={PeopleService.method.mergePeople}
      input={{ keepingId: keptId, mergingId: keptId === first.id ? second.id : first.id, proposalId: id }}
      onClose={onClose}
      onDone={onDone}
    >
      {(pending) =>
        nameKey(first.displayName) === nameKey(second.displayName) ? null : <KeptNameChoice people={pair} keptId={keptId} onChange={setKeptId} disabled={pending} />
      }
    </ConfirmWrite>
  )
}
