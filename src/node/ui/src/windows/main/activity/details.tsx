/** 右侧的详情：选中的活动、笔记或总结。每一条各自挂载（`key`），滚动位置与进行中的操作不会带到下一条。 */
import { useMutation, useQuery } from '@tanstack/react-query'
import { Lock, Sparkles } from 'lucide-react'
import { useState } from 'react'
import { AppList } from '@/components/app-icon'
import { Inspector, InspectorSection } from '@/components/inspector'
import { FactList, FactRow } from '@/components/list'
import { Markdown } from '@/components/markdown'
import { InlineError, LoadingState, QuietNotice } from '@/components/states'
import { Button } from '@/components/ui/button'
import { ConfirmDialog } from '@/components/ui/dialog'
import { Spinner } from '@/components/ui/feedback'
import { ActivityService } from '@/gen/amai/v1/activity_pb'
import { EvidenceService } from '@/gen/amai/v1/evidence_pb'
import { NoteService, type NoteRecord } from '@/gen/amai/v1/note_pb'
import type { ActivityRecord } from '@/gen/amai/v1/records_pb'
import { errorText } from '@/lib/errors'
import { formatDateTime, formatPercent, toDate } from '@/lib/format'
import { t } from '@/lib/i18n'
import { call, rpcQuery } from '@/lib/rpc'
import { useMainWindow } from '../frame'
import { EvidenceList } from '../memories/evidence-list'
import { originName } from '../memories/labels'
import { activityItem, useDayRefresh, useDayWrite, type DayItem } from './day'
import { PrivacyRow, TopicsRow } from './facts'
import { durationText, isPlaceholder, isUserProtected, timeRangeText, timesOf, titleOf } from './records'
import { ActivityScreenshots } from './screenshots'

interface DetailsProps {
  onClose: () => void
  onEdit: () => void
}

interface ActivityDetailsProps extends DetailsProps {
  activity: ActivityRecord
  /** 与它同时进行的其他活动，按开始时间。 */
  concurrent: readonly ActivityRecord[]
  onSelect: (item: DayItem) => void
}

export function ActivityDetails({ activity, concurrent, onSelect, onClose, onEdit }: ActivityDetailsProps) {
  const { open } = useMainWindow()
  const write = useDayWrite()
  const { id } = activity
  const { start, end } = timesOf(activity)
  return (
    <Inspector title={t('活动')} onClose={onClose}>
      <div className="flex flex-col gap-3.5">
        <div className="flex flex-col gap-1.5">
          <h3 className="text-title3 font-semibold wrap-anywhere select-text">{titleOf(activity)}</h3>
          <p className="text-callout text-muted-foreground tabular-nums">{`${timeRangeText(activity)} · ${durationText(activity)}`}</p>
        </div>
        {activity.summary ? <p className="leading-normal wrap-anywhere whitespace-pre-line select-text">{activity.summary}</p> : null}
        {concurrent.length > 0 ? (
          <div className="flex flex-col items-start gap-1">
            <h4 className="text-caption font-medium text-muted-foreground">{t('同时进行')}</h4>
            {concurrent.map((other) => (
              <Button
                key={other.id}
                variant="link"
                size="inline"
                className="max-w-full shrink justify-start text-left text-callout wrap-anywhere whitespace-normal"
                onClick={() => onSelect(activityItem(other.id))}
              >
                {`${titleOf(other)} · ${timeRangeText(other)}`}
              </Button>
            ))}
          </div>
        ) : null}
        <AppList appIds={activity.apps} limit={6} className="max-w-full text-callout text-muted-foreground" />
        <Actions
          isWorking={write.isPending}
          onEdit={onEdit}
          onDeleted={onClose}
          remove={() => call(ActivityService.method.deleteActivity, { id })}
          warning={t(
            '删除这条活动后无法恢复。引用它的记忆会保留，它们指向这条活动的来源会标为「来源已删除」。它依据的屏幕记录不会被删除，之后的整理可能再次生成类似的活动；要连同依据一起删除，请使用「删除时间段」。',
          )}
        />
        {write.error ? <InlineError error={write.error} /> : null}
        {isUserProtected(activity) ? (
          <QuietNotice icon={Lock} className="px-0 text-caption">
            {t('受你的保护：之后的整理只能延长它的时间、补充来源，不会改写或删除它。')}
          </QuietNotice>
        ) : isPlaceholder(activity) ? null : (
          <QuietNotice icon={Sparkles} className="px-0 text-caption">
            {t('由 Amai 根据屏幕内容整理，可能有误。你编辑之后，它就受你的保护。')}
          </QuietNotice>
        )}
      </div>
      <hr className="border-border" />
      <InspectorSection title={t('截图')}>
        <ActivityScreenshots activity={activity} />
        <Button variant="link" size="inline" className="self-start text-callout" onClick={() => open('screen', { from: start, to: end })}>
          {t('在屏幕记录中查看这段时间')}
        </Button>
      </InspectorSection>
      <Evidence activityId={id} />
      <InspectorSection title={t('详细信息')}>
        <FactList className="gap-2">
          <PrivacyRow
            level={activity.privacyLevel}
            basis={activity.privacyBasis}
            disabled={write.isPending}
            onSelect={(level) => write.mutate(() => call(ActivityService.method.setActivityPrivacy, { id, level }))}
          />
          <TopicsRow
            topics={activity.topics}
            disabled={write.isPending}
            onSelect={(categories) => write.mutate(() => call(ActivityService.method.setActivityTopics, categories ? { id, categories } : { id, automatic: true }))}
          />
          <FactRow label={t('由来')}>{originName(activity.origin)}</FactRow>
          {activity.confidence === undefined ? null : <FactRow label={t('置信度')}>{formatPercent(activity.confidence)}</FactRow>}
        </FactList>
      </InspectorSection>
    </Inspector>
  )
}

function Evidence({ activityId }: { activityId: string }) {
  const evidence = useQuery(rpcQuery(EvidenceService.method.listEvidence, { source: { ref: { case: 'activityId', value: activityId } } }))
  return (
    <InspectorSection title={t('证据')}>
      {evidence.data ? (
        <EvidenceList links={evidence.data.links} hiddenCount={evidence.data.hiddenCount} />
      ) : evidence.error ? (
        <InlineError error={t('证据没有读出来：{0}', errorText(evidence.error))} onRetry={() => void evidence.refetch()} />
      ) : (
        <LoadingState className="py-3" />
      )}
    </InspectorSection>
  )
}

export function NoteDetails({ note, onClose, onEdit }: DetailsProps & { note: NoteRecord }) {
  const write = useDayWrite()
  const { id, dayDigest } = note
  const updated = toDate(note.updateTime)
  return (
    <Inspector title={dayDigest ? t('总结') : t('笔记')} onClose={onClose}>
      <div className="flex flex-col gap-3.5">
        <Markdown className="leading-normal">{note.body.trim()}</Markdown>
        {dayDigest ? (
          <p className="text-caption text-muted-foreground">{t('总结由 Amai 生成，不在这里编辑。')}</p>
        ) : (
          <Actions
            isWorking={write.isPending}
            onEdit={onEdit}
            onDeleted={onClose}
            remove={() => call(NoteService.method.deleteNote, { id })}
            warning={t('删除这条笔记后无法恢复。')}
          />
        )}
        {write.error ? <InlineError error={write.error} /> : null}
      </div>
      <hr className="border-border" />
      <InspectorSection title={t('详细信息')}>
        <FactList className="gap-2">
          <PrivacyRow
            level={note.privacyLevel}
            basis={note.privacyBasis}
            disabled={write.isPending}
            {...(dayDigest ? {} : { onSelect: (level) => write.mutate(() => call(NoteService.method.setNotePrivacy, { id, level })) })}
          />
          <FactRow label={t('由来')}>{dayDigest ? t('系统生成') : originName(note.origin)}</FactRow>
          {updated ? <FactRow label={t('更新于')}>{formatDateTime(updated)}</FactRow> : null}
        </FactList>
      </InspectorSection>
    </Inspector>
  )
}

/** 从别处跳来看的那一条已经不在这一天里。 */
export function MissingDetails({ onClose }: { onClose: () => void }) {
  return (
    <Inspector title={t('活动')} onClose={onClose}>
      <p role="status" className="text-callout text-muted-foreground">
        {t('这一条已经不存在，可能刚被删除。')}
      </p>
    </Inspector>
  )
}

interface ActionsProps {
  /** 另一项改动正在进行。 */
  isWorking: boolean
  onEdit: () => void
  /** 真正删除。 */
  remove: () => Promise<unknown>
  onDeleted: () => void
  /** 删除之前说明后果。 */
  warning: string
}

function Actions({ isWorking, onEdit, remove, onDeleted, warning }: ActionsProps) {
  const [isAsking, setAsking] = useState(false)
  // 删掉之后这一栏立即关闭，不等重读：不能再对着已经不在的内容操作。
  const deletion = useMutation({ mutationFn: remove, onSuccess: onDeleted, onSettled: useDayRefresh() })
  return (
    <div className="flex items-center gap-2">
      <Button disabled={isWorking} onClick={onEdit}>
        {t('编辑')}
      </Button>
      <Button
        variant="destructive"
        disabled={isWorking}
        onClick={() => {
          deletion.reset()
          setAsking(true)
        }}
      >
        {t('删除…')}
      </Button>
      {isWorking ? <Spinner className="icon-13" /> : null}
      <ConfirmDialog
        open={isAsking}
        onOpenChange={setAsking}
        title={t('确认删除？')}
        description={warning}
        confirmLabel={t('删除')}
        destructive
        pending={deletion.isPending}
        error={deletion.error ? errorText(deletion.error) : null}
        onConfirm={() => deletion.mutate()}
      />
    </div>
  )
}
