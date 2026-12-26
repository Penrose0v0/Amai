/** 新建或编辑一条记忆。没有写成时草稿原样留着，并说明原因。 */
import { useMutation, useQueryClient } from '@tanstack/react-query'
import { useId, useRef, useState, type KeyboardEvent } from 'react'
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
import { hasCommandModifier } from '@/lib/platform'
import { ASSIGNABLE_LEVELS, privacyLevelAudience, privacyLevelName } from '@/lib/privacy'
import { call, invalidate } from '@/lib/rpc'
import { AttributeFields, attributeFields, fieldValues } from './attribute-fields'
import { memoryErrorText } from './labels'
import { CATEGORIES } from './organizer'

export interface CreatedMemory {
  id: string
  category: string
  /** 同一分类里已经有一条文字完全相同的，没有新建：`id` 是那一条。 */
  alreadyExisted: boolean
}

interface MemoryEditorProps {
  /** 新建时先选好的分类。编辑时不能换分类：换分类等于另写一条。 */
  category: string
  /** 要编辑的那一条；没有时是新建。 */
  memory?: MemoryRecord
  onClose: () => void
  onCreated?: (created: CreatedMemory) => void
}

export function MemoryEditor({ memory, onClose, onCreated, ...initial }: MemoryEditorProps) {
  const client = useQueryClient()
  // 打开时的内容：只写入改动过的部分，编辑期间它在别处变了也不把没动过的部分写回去。
  const [original] = useState(memory)
  const [category, setCategory] = useState(original?.category ?? initial.category)
  const [section, setSection] = useState(original?.section ?? '')
  const [text, setText] = useState(original?.text ?? '')
  const [fields, setFields] = useState(() => attributeFields(original?.attributes ?? {}))
  const [level, setLevel] = useState(PrivacyLevel.L1)
  const [problem, setProblem] = useState<string>()
  const textArea = useRef<HTMLTextAreaElement>(null)
  const form = useId()

  const save = useMutation({
    mutationFn: async (attributes: Record<string, string>) => {
      const named = section.trim() ? { section: section.trim() } : {}
      if (!original) {
        const { id, alreadyExisted } = await call(MemoryService.method.createMemory, { category, ...named, text: text.trim(), attributes, privacyLevel: level })
        return { id, category, alreadyExisted }
      }
      // 与原文逐字相同的部分不写入：导入的原文两端可能有空白，没有改动时不该被裁掉。
      const change = {
        ...(text === original.text ? {} : { text: text.trim() }),
        ...(section === (original.section ?? '') ? {} : { moveSection: true, ...named }),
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

  const submit = () => {
    if (save.isPending) return
    save.reset()
    const attributes = fieldValues(fields)
    if (text.trim() === '') {
      setProblem(t('文字不能为空。'))
      textArea.current?.focus()
    } else if (!attributes) {
      setProblem(t('有两个字段用了同一个名字。'))
    } else {
      setProblem(undefined)
      save.mutate(attributes)
    }
  }
  const submitFromText = (event: KeyboardEvent) => {
    // 文字里的回车是换行。
    if (event.key !== 'Enter' || !hasCommandModifier(event) || event.nativeEvent.isComposing) return
    event.preventDefault()
    submit()
  }
  const error = problem ?? (save.error ? memoryErrorText(save.error) : undefined)

  return (
    <Dialog open onOpenChange={(open) => (open || save.isPending ? undefined : onClose())}>
      <DialogContent
        title={original ? t('编辑记忆') : t('新建记忆')}
        className="w-[520px]"
        locked={save.isPending}
        // 点到外面不关闭：写了一半的内容会丢。
        onInteractOutside={(event) => event.preventDefault()}
        onOpenAutoFocus={(event) => {
          event.preventDefault()
          textArea.current?.focus()
          textArea.current?.setSelectionRange(text.length, text.length)
        }}
        footer={
          <>
            <Button size="medium" disabled={save.isPending} onClick={onClose}>
              {t('取消')}
            </Button>
            <Button size="medium" variant="primary" type="submit" form={form} disabled={save.isPending}>
              {save.isPending ? <Spinner className="icon-13" /> : null}
              {t('保存')}
            </Button>
          </>
        }
      >
        <form
          id={form}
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
                  <Select {...control} value={category} onValueChange={setCategory} options={CATEGORIES.map((value) => ({ value, label: categoryName(value) }))} />
                )}
              </FormRow>
            )}
            <FormRow label={t('小节')}>
              {(control) => <Input {...control} className="w-72" placeholder={t('不填表示不属于任何小节')} value={section} onChange={(event) => setSection(event.target.value)} />}
            </FormRow>
            <FormRow label={t('文字')} stacked>
              {(control) => (
                <Textarea
                  {...control}
                  ref={textArea}
                  className="max-h-72 min-h-20"
                  aria-invalid={problem !== undefined && text.trim() === ''}
                  value={text}
                  onChange={(event) => setText(event.target.value)}
                  onKeyDown={submitFromText}
                />
              )}
            </FormRow>
          </FormSection>
          <AttributeFields fields={fields} onChange={setFields} />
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
          {original ? <FormContent className="px-2.5 py-0 text-callout text-muted-foreground">{t('保存之后，这条记忆受你的保护；修改前的版本留在历史版本里。')}</FormContent> : null}
          {error ? (
            <div key={error} ref={reveal} className="scroll-my-4">
              <InlineError error={error} className="px-2.5" />
            </div>
          ) : null}
        </form>
      </DialogContent>
    </Dialog>
  )
}

/** 表单长到要滚动时，失败的说明可能在看不见的地方：出现时滚进来。 */
const reveal = (element: HTMLElement | null) => element?.scrollIntoView({ block: 'nearest' })

function isSame(a: Readonly<Record<string, string>>, b: Readonly<Record<string, string>>): boolean {
  const names = Object.keys(a)
  return names.length === Object.keys(b).length && names.every((name) => Object.hasOwn(b, name) && a[name] === b[name])
}
