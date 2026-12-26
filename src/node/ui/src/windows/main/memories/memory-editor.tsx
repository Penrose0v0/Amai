/** 新建或编辑一条记忆。没有写成时草稿原样留着，并说明原因。 */
import { useMutation, useQueryClient } from '@tanstack/react-query'
import { useEffect, useId, useRef, useState, type KeyboardEvent } from 'react'
import { FormContent, FormRow, FormSection } from '@/components/form'
import { InlineError } from '@/components/states'
import { Button } from '@/components/ui/button'
import { Dialog, DialogContent } from '@/components/ui/dialog'
import { Spinner } from '@/components/ui/feedback'
import { Input, Textarea } from '@/components/ui/input'
import { Select } from '@/components/ui/menu'
import { PrivacyLevel } from '@/gen/amai/v1/common_pb'
import { MemoryService } from '@/gen/amai/v1/memory_pb'
import type { MemoryRecord } from '@/gen/amai/v1/records_pb'
import { t } from '@/lib/i18n'
import { categoryName } from '@/lib/memory-categories'
import { hasCommandModifier, isComposing } from '@/lib/platform'
import { ASSIGNABLE_LEVELS, privacyLevelAudience, privacyLevelName } from '@/lib/privacy'
import { call, invalidate } from '@/lib/rpc'
import { AttributeFields, attributeFields, duplicateField, fieldValues } from './attribute-fields'
import { memoryErrorText } from './labels'
import { CATEGORIES } from './organizer'

export interface CreatedMemory {
  id: string
  category: string
  /** 同一分类里已经有一条文字完全相同的，没有新建：`id` 是那一条。 */
  alreadyExisted: boolean
}

/** 发出之前就看得出来的问题，出在文字上，或出在某一行字段上。 */
interface DraftProblem {
  message: string
  at: 'text' | number
}

interface MemoryEditorProps {
  /** 新建时先选好的分类。编辑时不能换分类：换分类等于另写一条。 */
  category: string
  /** 要编辑的那一条；没有时是新建。 */
  memory?: MemoryRecord
  onClose: () => void
  onCreated?: (created: CreatedMemory) => void
}

export function MemoryEditor({ memory, category, onClose, onCreated }: MemoryEditorProps) {
  const client = useQueryClient()
  // 打开时的内容：只写入改动过的部分，编辑期间它在别处变了也不把没动过的部分写回去。
  const [original] = useState(memory)
  const [draft, setDraft] = useState(() => ({
    category,
    section: memory?.section ?? '',
    text: memory?.text ?? '',
    fields: attributeFields(memory?.attributes ?? {}),
    level: PrivacyLevel.L1,
  }))
  const [problem, setProblem] = useState<DraftProblem>()
  const form = useRef<HTMLFormElement>(null)
  const textArea = useRef<HTMLTextAreaElement>(null)
  const formId = useId()

  const save = useMutation({
    mutationFn: async () => {
      const [text, section, attributes] = [draft.text.trim(), draft.section.trim(), fieldValues(draft.fields)]
      const named = section ? { section } : {}
      if (!original) {
        const { id, alreadyExisted } = await call(MemoryService.method.createMemory, { category: draft.category, ...named, text, attributes, privacyLevel: draft.level })
        return { id, category: draft.category, alreadyExisted }
      }
      // 与原文逐字相同的部分不写入：导入的原文两端可能有空白，没有改动时不该被裁掉。
      const change = {
        ...(draft.text === original.text ? {} : { text }),
        ...(draft.section === (original.section ?? '') ? {} : { moveSection: true, ...named }),
        ...(isSame(attributes, original.attributes) ? {} : { attributes: { values: attributes } }),
      }
      if (Object.keys(change).length > 0) await call(MemoryService.method.updateMemory, { id: original.id, ...change })
      return undefined
    },
    onSuccess: (created) => {
      void invalidate(client, MemoryService)
      onClose()
      if (created) onCreated?.(created)
    },
  })
  const error = problem?.message ?? (save.error ? memoryErrorText(save.error) : undefined)

  useEffect(() => {
    // 有问题的那一格可能滚到了看不见的地方：焦点过去，它也就露出来了。
    if (problem) form.current?.querySelector<HTMLElement>('[aria-invalid="true"]')?.focus()
  }, [problem])

  const change = (part: Partial<typeof draft>) => {
    setDraft({ ...draft, ...part })
    setProblem(undefined)
    if (save.isError) save.reset()
  }
  const submit = () => {
    if (save.isPending) return
    const duplicate = duplicateField(draft.fields)
    if (draft.text.trim() === '') setProblem({ message: t('文字不能为空。'), at: 'text' })
    else if (duplicate !== undefined) setProblem({ message: t('有两个字段用了同一个名字。'), at: duplicate })
    else save.mutate()
  }
  const submitFromText = (event: KeyboardEvent) => {
    // 文字里的回车是换行。
    if (event.key !== 'Enter' || !hasCommandModifier(event) || isComposing(event.nativeEvent)) return
    event.preventDefault()
    submit()
  }

  return (
    <Dialog open onOpenChange={() => onClose()}>
      <DialogContent
        title={original ? t('编辑记忆') : t('新建记忆')}
        className="w-[520px]"
        locked={save.isPending}
        // 点到外面不关闭：写了一半的内容会丢。
        onInteractOutside={(event) => event.preventDefault()}
        onOpenAutoFocus={(event) => {
          event.preventDefault()
          textArea.current?.focus()
          textArea.current?.setSelectionRange(draft.text.length, draft.text.length)
        }}
        footer={
          <>
            {/* 表单长到要滚动，说明放在按钮旁边才一定看得见。 */}
            {error ? <InlineError className="mr-auto min-w-0 windows:order-last" error={error} /> : null}
            <Button size="medium" disabled={save.isPending} onClick={onClose}>
              {t('取消')}
            </Button>
            <Button size="medium" variant="primary" type="submit" form={formId} disabled={save.isPending}>
              {save.isPending ? <Spinner className="icon-13" /> : null}
              {t('保存')}
            </Button>
          </>
        }
      >
        <form
          ref={form}
          id={formId}
          className="flex flex-col gap-4"
          onSubmit={(event) => {
            event.preventDefault()
            submit()
          }}
        >
          <FormSection>
            {original ? (
              <FormRow label={t('分类')}>{categoryName(original.category)}</FormRow>
            ) : (
              <FormRow label={t('分类')}>
                {(control) => (
                  <Select
                    {...control}
                    value={draft.category}
                    onValueChange={(value) => change({ category: value })}
                    options={CATEGORIES.map((value) => ({ value, label: categoryName(value) }))}
                  />
                )}
              </FormRow>
            )}
            <FormRow label={t('小节')}>
              {(control) => (
                <Input {...control} className="w-72" placeholder={t('不填表示不属于任何小节')} value={draft.section} onChange={(event) => change({ section: event.target.value })} />
              )}
            </FormRow>
            <FormRow label={t('文字')} stacked>
              {(control) => (
                <Textarea
                  {...control}
                  ref={textArea}
                  className="max-h-72 min-h-20"
                  aria-invalid={problem?.at === 'text'}
                  value={draft.text}
                  onChange={(event) => change({ text: event.target.value })}
                  onKeyDown={submitFromText}
                />
              )}
            </FormRow>
          </FormSection>
          <AttributeFields fields={draft.fields} invalid={typeof problem?.at === 'number' ? problem.at : undefined} onChange={(fields) => change({ fields })} />
          {original ? (
            <FormContent className="px-2.5 py-0 text-callout text-muted-foreground">{t('保存之后，这条记忆受你的保护；修改前的版本留在历史版本里。')}</FormContent>
          ) : (
            <FormSection footer={privacyLevelAudience(draft.level)}>
              <FormRow label={t('隐私等级')}>
                {(control) => (
                  <Select
                    {...control}
                    value={String(draft.level)}
                    onValueChange={(value) => change({ level: Number(value) })}
                    options={ASSIGNABLE_LEVELS.map((value) => ({ value: String(value), label: privacyLevelName(value) }))}
                  />
                )}
              </FormRow>
            </FormSection>
          )}
        </form>
      </DialogContent>
    </Dialog>
  )
}

function isSame(a: Readonly<Record<string, string>>, b: Readonly<Record<string, string>>): boolean {
  const names = Object.keys(a)
  return names.length === Object.keys(b).length && names.every((name) => Object.hasOwn(b, name) && a[name] === b[name])
}
