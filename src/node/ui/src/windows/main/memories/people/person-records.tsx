/** 档案本身（不是它关联的记忆）的记录：依据的来源、每次修改之前的样子、并入它的旧档案。没有记录时什么都不显示。 */
import { useQuery } from '@tanstack/react-query'
import { History } from 'lucide-react'
import { useState } from 'react'
import { Card, CardHeader } from '@/components/card'
import { MinorHeading } from '@/components/layout'
import { DisclosureLine } from '@/components/list'
import { InlineError } from '@/components/states'
import { Button } from '@/components/ui/button'
import { PeopleService, PersonMergeStatus, type PersonMergeRecord, type PersonRevision } from '@/gen/amai/v1/people_pb'
import type { EvidenceLink, PersonRecord } from '@/gen/amai/v1/records_pb'
import { formatDateTime, toDate } from '@/lib/format'
import { t } from '@/lib/i18n'
import { rpcQuery } from '@/lib/rpc'
import { EvidenceList } from '../evidence-list'
import { ConfirmWrite } from './confirm-write'
import { personErrorText } from './person-errors'
import { attributeRows, listNames } from './person-text'

export function PersonRecords({ person }: { person: PersonRecord }) {
  const { id: personId } = person
  const sources = useQuery(rpcQuery(PeopleService.method.listPersonSources, { personId }))
  const revisions = useQuery(rpcQuery(PeopleService.method.listPersonRevisions, { personId }))
  const merges = useQuery(rpcQuery(PeopleService.method.listPersonMerges, { statuses: [PersonMergeStatus.MERGED], involving: personId }))
  const profiles = useQuery(rpcQuery(PeopleService.method.listMergedProfiles, { personId }))
  const links = sources.data?.sources ?? []
  const changes = revisions.data?.revisions ?? []
  // 这份档案并进别处的那些不算：它们记在保留下来的那份上。
  const absorbed = merges.data?.merges.filter(({ keptId }) => keptId === personId) ?? []
  const failed = [sources, revisions, merges, profiles].filter(({ isLoadingError }) => isLoadingError)
  if (links.length === 0 && changes.length === 0 && absorbed.length === 0 && failed.length === 0) return null
  return (
    <Card className="pb-2.5">
      <CardHeader title={t('档案记录')} icon={History} />
      {failed[0] ? <InlineError className="px-2.5 py-1" error={personErrorText(failed[0].error)} onRetry={() => failed.forEach(({ refetch }) => void refetch())} /> : null}
      {links.length > 0 ? <Sources links={links} /> : null}
      {changes.length > 0 ? <Revisions revisions={changes} /> : null}
      {absorbed.length > 0 ? <Merges person={person} merges={absorbed} names={new Map(profiles.data?.people.map(({ id, displayName }) => [id, displayName]))} /> : null}
    </Card>
  )
}

/** 展开之后的内容与标题的文字对齐。 */
const DETAIL = 'flex flex-col gap-2.5 pr-2.5 pb-2 pl-7'

function Sources({ links }: { links: readonly EvidenceLink[] }) {
  const [expanded, setExpanded] = useState(false)
  return (
    <>
      <DisclosureLine expanded={expanded} onClick={() => setExpanded(!expanded)}>
        {t('来源证据 · {0} 条', links.length)}
      </DisclosureLine>
      {expanded ? (
        <div className={DETAIL}>
          <p className="text-callout text-muted-foreground">{t('这份档案的名称与信息依据的是下面这些内容。每条记忆另有自己的证据，在记忆的详情里。')}</p>
          <EvidenceList links={links} />
        </div>
      ) : null}
    </>
  )
}

/** 从新到旧，每一条是那次修改之前的样子。 */
function Revisions({ revisions }: { revisions: readonly PersonRevision[] }) {
  const [expanded, setExpanded] = useState(false)
  return (
    <>
      <DisclosureLine expanded={expanded} onClick={() => setExpanded(!expanded)}>
        {t('档案的修改记录 · {0} 次', revisions.length)}
      </DisclosureLine>
      {expanded ? (
        <ul className={DETAIL}>
          {revisions.toReversed().map((revision, index) => (
            <li key={index} className="flex flex-col gap-[3px] text-callout wrap-anywhere select-text">
              <p className="text-caption text-muted-foreground tabular-nums">{revisionCaption(revision)}</p>
              <p className="font-medium">{revision.displayName}</p>
              {revision.aliases.length > 0 ? <p>{t('又名 {0}', listNames(revision.aliases))}</p> : null}
              {attributeRows(revision.attributes).map(({ key, label, value }) => (
                <p key={key} className="whitespace-pre-line">
                  <span className="mr-2 text-muted-foreground">{label}</span>
                  {value}
                </p>
              ))}
            </li>
          ))}
        </ul>
      ) : null}
    </>
  )
}

/** 那次修改是谁在什么时候做的。 */
function revisionCaption({ changedBy, changeTime }: PersonRevision): string {
  const at = toDate(changeTime)
  const time = at ? formatDateTime(at) : ''
  return (changedBy === 'user' ? t('{0} 你修改之前', time) : t('{0} Amai 修改之前', time)).trim()
}

function Merges({ person, merges, names }: { person: PersonRecord; merges: readonly PersonMergeRecord[]; names: ReadonlyMap<string, string> }) {
  const [undoing, setUndoing] = useState<PersonMergeRecord>()
  const undoingName = undoing && names.get(undoing.mergedId)
  return (
    <section>
      <MinorHeading className="px-2.5 pt-2 pb-px">{t('合并记录')}</MinorHeading>
      <ul>
        {merges.map((merge) => {
          const name = names.get(merge.mergedId)
          const at = toDate(merge.resolveTime ?? merge.createTime)
          return (
            <li key={String(merge.id)} className="flex items-baseline gap-3 px-2.5 py-[5px]">
              <div className="min-w-0 flex-1 wrap-anywhere">
                <p>{name ? t('已并入：{0}', name) : t('已并入另一份档案')}</p>
                {at ? <p className="mt-0.5 text-caption text-faint-foreground tabular-nums">{formatDateTime(at)}</p> : null}
              </div>
              <Button variant="link" size="inline" onClick={() => setUndoing(merge)}>
                {t('撤销合并…')}
              </Button>
            </li>
          )
        })}
      </ul>
      {undoing ? (
        <ConfirmWrite
          title={undoingName ? t('撤销与「{0}」的合并？', undoingName) : t('撤销这次合并？')}
          description={t(
            '「{0}」会恢复成一份独立的档案，连同它原来的名称、别名、信息与关联的记忆。合并之后新关联到「{1}」的记忆留在这里。撤销之后，Amai 不会再建议合并这两份档案。',
            undoingName ?? t('被并入的那份档案'),
            person.displayName,
          )}
          confirmLabel={t('撤销合并')}
          method={PeopleService.method.undoPersonMerge}
          input={{ mergeId: undoing.id }}
          onClose={() => setUndoing(undefined)}
        />
      ) : null}
    </section>
  )
}
