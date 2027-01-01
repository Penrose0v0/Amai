/** 编辑活动、写笔记的对话框。保存失败时留着，写的内容不会丢。 */
import { timestampFromDate } from '@bufbuild/protobuf/wkt'
import { Code, ConnectError } from '@connectrpc/connect'
import { useMutation } from '@tanstack/react-query'
import { useId, useState, type ReactNode, type SubmitEvent } from 'react'
import { FormRow, FormSection } from '@/components/form'
import { InlineError } from '@/components/states'
import { Button } from '@/components/ui/button'
import { Dialog, DialogClose, DialogContent } from '@/components/ui/dialog'
import { Spinner } from '@/components/ui/feedback'
import { DateTimeInput, Input, Textarea } from '@/components/ui/input'
import { Select } from '@/components/ui/menu'
import { ActivityService } from '@/gen/amai/v1/activity_pb'
import { PrivacyLevel } from '@/gen/amai/v1/common_pb'
import { NoteService, type NoteRecord } from '@/gen/amai/v1/note_pb'
import type { ActivityRecord } from '@/gen/amai/v1/records_pb'
import { dayString } from '@/lib/format'
import { t } from '@/lib/i18n'
import { ASSIGNABLE_LEVELS, privacyLevelAudience, privacyLevelName } from '@/lib/privacy'
import { call } from '@/lib/rpc'
import { useDayRefresh } from './day'
import { timesOf } from './records'

/** 用户改过的几项；没有动过的不在里面。 */
interface Draft {
  title?: string
  summary?: string
  start?: Date
  end?: Date
}

interface ActivityEditorProps {
  activity: ActivityRecord
  onClose: () => void
  /** 保存之后它所在的那一天：改了开始时间，可能已经不是原来那天。 */
  onSaved: (day: string) => void
}

export function ActivityEditor({ activity, onClose, onSaved }: ActivityEditorProps) {
  const [draft, setDraft] = useState<Draft>({})
  const [problem, setProblem] = useState<string>()
  const save = useMutation({ mutationFn: () => saveActivity(activity.id, draft), onSettled: useDayRefresh() })
  const { title, summary, start, end } = { title: activity.title, summary: activity.summary, ...timesOf(activity), ...draft }
  const change = (changes: Draft) => setDraft({ ...draft, ...changes })
  const submit = () => {
    const found = title.trim() === '' ? t('文字不能为空。') : end < start ? t('结束时间不能早于开始时间。') : undefined
    setProblem(found)
    if (!found) save.mutate(undefined, { onSuccess: onSaved })
  }
  return (
    <EditorDialog title={t('编辑活动')} isSaving={save.isPending} error={problem ?? save.error} onSubmit={submit} onClose={onClose}>
      <FormSection footer={t('保存之后，这条活动受你的保护：之后的整理不会改写或删除它。')}>
        <FormRow label={t('标题')} stacked>
          {(control) => <Input {...control} value={title} onChange={(event) => change({ title: event.target.value })} />}
        </FormRow>
        <FormRow label={t('摘要')} stacked>
          {(control) => <Textarea {...control} className="min-h-[70px]" value={summary} onChange={(event) => change({ summary: event.target.value })} />}
        </FormRow>
        <FormRow label={t('开始')}>{(control) => <DateTimeInput {...control} value={start} onChange={(value) => change({ start: value })} />}</FormRow>
        <FormRow label={t('结束')}>{(control) => <DateTimeInput {...control} value={end} onChange={(value) => change({ end: value })} />}</FormRow>
      </FormSection>
    </EditorDialog>
  )
}

/** 写入用户改过的几项，返回它归到了哪一天。 */
async function saveActivity(id: string, draft: Draft): Promise<string> {
  // 对已经删除的标识写入会把它重新建出来，先确认它还在。没有改过的以这时的内容为准：编辑期间，正在进行的活动可能又延长了。
  const { activity: current } = await call(ActivityService.method.getActivity, { id })
  if (!current) throw new ConnectError('activity not found', Code.NotFound)
  const { title = current.title, summary = current.summary, start, end } = draft
  const day = start ? dayString(start) : current.day
  await call(ActivityService.method.saveActivity, {
    activity: {
      id,
      day,
      startTime: start ? timestampFromDate(start) : current.startTime,
      endTime: end ? timestampFromDate(end) : current.endTime,
      title: title.trim(),
      summary: summary.trim(),
      category: current.category,
      apps: current.apps,
      confidence: current.confidence,
      status: current.status,
      // 契约要求给出，已有的活动不会因此改变等级。
      privacyLevel: current.privacyLevel || PrivacyLevel.L1,
    },
  })
  return day
}

interface NoteEditorProps {
  /** 新建时写在哪一天。 */
  day: string
  /** 要修改的笔记；不给时新建。 */
  note?: NoteRecord
  onClose: () => void
  onSaved: (id: string) => void
}

/** 正文按写下的原样保存，不裁剪首尾的空白。 */
export function NoteEditor({ day, note, onClose, onSaved }: NoteEditorProps) {
  const [body, setBody] = useState(note?.body ?? '')
  const [level, setLevel] = useState<PrivacyLevel>(PrivacyLevel.L1)
  const [problem, setProblem] = useState<string>()
  const save = useMutation({
    mutationFn: async () => {
      if (!note) return (await call(NoteService.method.createNote, { scope: { scope: { case: 'day', value: day } }, body, privacyLevel: level })).id
      await call(NoteService.method.updateNote, { id: note.id, body })
      return note.id
    },
    onSettled: useDayRefresh(),
  })
  const title = note ? t('编辑笔记') : t('新建笔记')
  const submit = () => {
    const isEmpty = body.trim() === ''
    setProblem(isEmpty ? t('文字不能为空。') : undefined)
    if (!isEmpty) save.mutate(undefined, { onSuccess: onSaved })
  }
  return (
    <EditorDialog title={title} isSaving={save.isPending} error={problem ?? save.error} onSubmit={submit} onClose={onClose}>
      <Textarea aria-label={title} className="max-h-[45vh] min-h-[140px]" value={body} onChange={(event) => setBody(event.target.value)} />
      {note ? null : (
        <FormSection>
          <FormRow label={t('隐私等级')} description={privacyLevelAudience(level)}>
            {(control) => (
              <Select
                {...control}
                value={String(level)}
                onValueChange={(value) => setLevel(Number(value))}
                options={ASSIGNABLE_LEVELS.map((value) => ({ value: String(value), label: privacyLevelName(value) }))}
              />
            )}
          </FormRow>
        </FormSection>
      )}
      <p className="text-callout text-muted-foreground">{t('笔记按你写下的原样保存，只有你能修改。')}</p>
    </EditorDialog>
  )
}

interface EditorDialogProps {
  title: string
  isSaving: boolean
  /** 说明文字，或保存失败的错误。 */
  error: unknown
  onSubmit: () => void
  onClose: () => void
  children: ReactNode
}

function EditorDialog({ title, isSaving, error, onSubmit, onClose, children }: EditorDialogProps) {
  const form = useId()
  const submit = (event: SubmitEvent) => {
    event.preventDefault()
    if (!isSaving) onSubmit()
  }
  return (
    <Dialog open onOpenChange={onClose}>
      <DialogContent
        title={title}
        className="w-[480px]"
        locked={isSaving}
        footer={
          <>
            <DialogClose asChild>
              <Button size="medium" disabled={isSaving}>
                {t('取消')}
              </Button>
            </DialogClose>
            <Button type="submit" form={form} size="medium" variant="primary" disabled={isSaving}>
              {isSaving ? <Spinner className="icon-13" /> : null}
              {t('保存')}
            </Button>
          </>
        }
      >
        <form id={form} className="flex flex-col gap-3" onSubmit={submit}>
          {children}
          {error ? <InlineError error={error} /> : null}
        </form>
      </DialogContent>
    </Dialog>
  )
}
