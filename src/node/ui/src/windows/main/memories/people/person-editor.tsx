/** 新建或编辑一份档案：名称、别名、有固定名称的几项信息，以及自己起名的项。怎样算合规、改动了哪些见 person-draft.ts。 */
import { useMutation, useQuery } from '@tanstack/react-query'
import { CircleMinus } from 'lucide-react'
import { useEffect, useId, useLayoutEffect, useRef, useState, type ComponentProps, type FormEvent, type KeyboardEvent } from 'react'
import { FormContent, FormRow, FormSection } from '@/components/form'
import { InlineError } from '@/components/states'
import { Button } from '@/components/ui/button'
import { Dialog, DialogContent } from '@/components/ui/dialog'
import { Spinner, Tooltip } from '@/components/ui/feedback'
import { Input, Textarea } from '@/components/ui/input'
import { Select } from '@/components/ui/menu'
import { PrivacyLevel } from '@/gen/amai/v1/common_pb'
import { PeopleService } from '@/gen/amai/v1/people_pb'
import type { PersonRecord } from '@/gen/amai/v1/records_pb'
import { t } from '@/lib/i18n'
import { isComposing } from '@/lib/platform'
import { ASSIGNABLE_LEVELS, privacyLevelAudience, privacyLevelName } from '@/lib/privacy'
import { call, rpcQuery } from '@/lib/rpc'
import { cn } from '@/lib/utils'
import { AttributeFields } from '../attribute-fields'
import { changesFrom, draftOf, readDraft, rowsNamedAfter, type AliasRow, type DraftProblem, type PersonDraft, type PersonProfile } from './person-draft'
import { personErrorText } from './person-errors'
import { attributeLabel, isNameTaken, listNames, RECOMMENDED_ATTRIBUTES } from './person-text'

interface PersonEditorProps {
  /** 要编辑的档案；没有给出时是新建。 */
  person?: PersonRecord
  /** 新建之后顺手关联的那条记忆。 */
  memoryId?: string
  /** 取消，或者已经保存；新建成功时带着新档案的标识。 */
  onClose: (createdId?: string) => void
}

/** 挂载时就是打开的。 */
export function PersonEditor({ person, memoryId, onClose }: PersonEditorProps) {
  // 编辑期间这份档案可能在别处有了变化：与打开时的样子比较，才不会把别处新加的内容当成是用户去掉的。
  const [original] = useState(person)
  const [draft, setDraft] = useState(() => draftOf(person))
  const [level, setLevel] = useState<PrivacyLevel>(PrivacyLevel.L1)
  const [problem, setProblem] = useState<DraftProblem>()
  const people = useQuery(rpcQuery(PeopleService.method.listPeopleOverview, {}))
  const absorbed = useQuery({ ...rpcQuery(PeopleService.method.listMergedProfiles, { personId: original?.id ?? '' }), enabled: original !== undefined })
  const save = useMutation({
    mutationFn: async (profile: PersonProfile): Promise<string | undefined> => {
      if (!original) {
        const created = await call(PeopleService.method.createPerson, { ...profile, privacyLevel: level, memoryIds: memoryId ? [memoryId] : [] })
        return created.person?.id
      }
      const changes = changesFrom(original, profile)
      if (changes) {
        const { displayName, aliases, attributes } = changes
        await call(PeopleService.method.updatePerson, {
          id: original.id,
          ...(displayName === undefined ? {} : { displayName }),
          ...(aliases ? { aliases: { values: aliases } } : {}),
          ...(attributes ? { attributes: { values: attributes } } : {}),
        })
      }
      return undefined
    },
    onSuccess: (createdId) => onClose(createdId),
  })
  const form = useRef<HTMLFormElement>(null)
  const formId = useId()
  const error = problem?.message ?? (save.error ? personErrorText(save.error) : undefined)

  useEffect(() => {
    // 出错的那一格可能滚到了看不见的地方：焦点过去，它也就露出来了。
    if (problem) form.current?.querySelector<HTMLElement>('[aria-invalid="true"]')?.focus()
  }, [problem])

  const change = (part: Partial<PersonDraft>) => {
    setDraft({ ...draft, ...part })
    setProblem(undefined)
    if (save.isError) save.reset()
  }
  const submit = (event: FormEvent) => {
    event.preventDefault()
    if (save.isPending) return
    const profile = readDraft(draft)
    if ('message' in profile) setProblem(profile)
    else save.mutate(profile)
  }

  return (
    <Dialog open onOpenChange={() => onClose()}>
      <DialogContent
        title={original ? t('编辑人物') : t('新建人物')}
        className="w-[520px]"
        locked={save.isPending}
        // 点到外面不关闭：填了一半的内容会丢。
        onInteractOutside={(event) => event.preventDefault()}
        footer={
          <>
            {/* 表单长到要滚动，说明放在按钮旁边才一定看得见。 */}
            {error ? <InlineError className="mr-auto min-w-0 windows:order-last" error={error} /> : null}
            <Button size="medium" disabled={save.isPending} onClick={() => onClose()}>
              {t('取消')}
            </Button>
            <Button size="medium" variant="primary" type="submit" form={formId} disabled={save.isPending}>
              {save.isPending ? <Spinner className="icon-13" /> : null}
              {t('保存')}
            </Button>
          </>
        }
      >
        <form ref={form} id={formId} noValidate className="flex flex-col gap-4" onSubmit={submit}>
          <FormSection
            footer={
              isNameTaken(draft.name, people.data?.people ?? [], original?.id) ? (
                <p role="status">{t('已经有一份同名的档案。同名不代表是同一个人：保存之后会是两份独立的档案。')}</p>
              ) : null
            }
          >
            <FormRow label={t('名称')}>
              {(control) => (
                <Input {...control} autoFocus className={FIELD} aria-invalid={problem?.at === 'name'} value={draft.name} onChange={(event) => change({ name: event.target.value })} />
              )}
            </FormRow>
          </FormSection>
          <Aliases rows={draft.aliases} fixed={rowsNamedAfter(absorbed.data?.people ?? [], original)} onChange={(aliases) => change({ aliases })} />
          <FormSection title={t('基本信息')}>
            {RECOMMENDED_ATTRIBUTES.map((key) => (
              <FormRow key={key} label={attributeLabel(key)}>
                {(control) => (
                  <GrowingField
                    {...control}
                    className={FIELD}
                    value={draft.recommended[key] ?? ''}
                    onChange={(event) => change({ recommended: { ...draft.recommended, [key]: event.target.value } })}
                  />
                )}
              </FormRow>
            ))}
          </FormSection>
          <AttributeFields
            labels={{ title: t('其他信息'), add: t('添加一项'), remove: t('删除这一项') }}
            fields={draft.custom}
            {...(typeof problem?.at === 'number' ? { invalid: problem.at } : {})}
            onChange={(custom) => change({ custom })}
          />
          {original ? null : (
            <FormSection footer={privacyLevelAudience(level)}>
              <FormRow label={t('隐私等级')}>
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
          <FormContent className="px-2.5 py-0 text-callout text-muted-foreground">
            {original ? t('保存之后，这份档案受你的保护；修改之前的样子留在档案的修改记录里。') : t('你建的档案受你的保护：Amai 可以为它关联记忆，但不会改写或删除它。')}
          </FormContent>
        </form>
      </DialogContent>
    </Dialog>
  )
}

/** 右边一列控件的宽度，各行相同。 */
const FIELD = 'w-72'

interface AliasesProps {
  rows: readonly AliasRow[]
  /** 改不了也去不掉的那几行。 */
  fixed: ReadonlySet<number>
  onChange: (rows: AliasRow[]) => void
}

function Aliases({ rows, fixed, onChange }: AliasesProps) {
  const addButton = useRef<HTMLButtonElement>(null)
  const kept = rows.filter(({ id }) => fixed.has(id)).map(({ text }) => text)
  return (
    <FormSection title={t('别名')} footer={kept.length > 0 ? t('并入的档案的名称始终是别名（{0}）。要去掉，请撤销那次合并。', listNames(kept)) : null}>
      {rows.map(({ id, text }) => (
        <FormContent key={id} className="flex items-center gap-2 py-2">
          {/* 只有刚添加的行是空的：焦点直接进去。 */}
          <Input
            aria-label={t('别名')}
            placeholder={t('这个人的另一种称呼')}
            disabled={fixed.has(id)}
            autoFocus={text === ''}
            value={text}
            onChange={(event) => onChange(rows.map((row) => (row.id === id ? { id, text: event.target.value } : row)))}
          />
          <Tooltip content={t('删除这个别名')}>
            <Button
              variant="ghost"
              size="icon-small"
              aria-label={t('删除这个别名')}
              disabled={fixed.has(id)}
              onClick={() => {
                onChange(rows.filter((row) => row.id !== id))
                addButton.current?.focus()
              }}
            >
              <CircleMinus className="icon-14 text-muted-foreground" aria-hidden />
            </Button>
          </Tooltip>
        </FormContent>
      ))}
      <FormContent className="py-2">
        <Button ref={addButton} variant="link" size="inline" onClick={() => onChange([...rows, { id: Math.max(-1, ...rows.map(({ id }) => id)) + 1, text: '' }])}>
          {t('添加别名')}
        </Button>
      </FormContent>
    </FormSection>
  )
}

/** 信息可以有好几行：随内容长高，到四行为止。Enter 保存，与单行的输入框一样；换行用 Shift 或 Option 加 Enter。 */
function GrowingField({ className, ...props }: ComponentProps<'textarea'>) {
  const ref = useRef<HTMLTextAreaElement>(null)
  useLayoutEffect(() => {
    // 较早的 WebKit 没有 field-sizing，高度要自己算。
    if (!ref.current || CSS.supports('field-sizing', 'content')) return
    ref.current.style.height = 'auto'
    ref.current.style.height = `${ref.current.scrollHeight + 2}px`
  }, [props.value])
  const submitOnEnter = (event: KeyboardEvent<HTMLTextAreaElement>) => {
    if (event.key !== 'Enter' || event.shiftKey || event.altKey || isComposing(event.nativeEvent)) return
    event.preventDefault()
    event.currentTarget.form?.requestSubmit()
  }
  // 只有一行时与输入框同高（28px，边框各 1px）；两个系统的行高不同。
  return <Textarea ref={ref} rows={1} className={cn('block max-h-[calc(3lh+28px)] min-h-7 py-[calc((26px-1lh)/2)]', className)} onKeyDown={submitOnEnter} {...props} />
}
