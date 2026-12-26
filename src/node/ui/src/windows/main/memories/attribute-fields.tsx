/** 结构化字段的编辑：一行一个名称与一个值。记忆与人物档案的编辑共用。 */
import { CircleMinus } from 'lucide-react'
import { useRef, useState } from 'react'
import { FormContent, FormSection } from '@/components/form'
import { Button } from '@/components/ui/button'
import { Tooltip } from '@/components/ui/feedback'
import { Input } from '@/components/ui/input'
import { t } from '@/lib/i18n'

export interface AttributeField {
  /** 只用来认出是哪一行：名称会改，也会暂时重复或为空。 */
  id: number
  name: string
  value: string
}

export function attributeFields(attributes: Readonly<Record<string, string>>): AttributeField[] {
  return Object.keys(attributes)
    .toSorted()
    .map((name, id) => ({ id, name, value: attributes[name] ?? '' }))
}

/** 要写入的字段：两端的空白去掉，没有名称的行不算。 */
export function fieldValues(fields: readonly AttributeField[]): Record<string, string> {
  return Object.fromEntries(fields.map(({ name, value }) => [name.trim(), value.trim()] as const).filter(([name]) => name !== ''))
}

/** 与前面某一行重名的那一行：写入时后一个会盖掉前一个，要先改掉。 */
export function duplicateField(fields: readonly AttributeField[]): number | undefined {
  const names = fields.map(({ name }) => name.trim())
  return fields.find((_, index) => names[index] !== '' && names.indexOf(names[index]!) < index)?.id
}

/** 新加的一行直接可以打字。 */
const focusOnMount = (input: HTMLInputElement | null) => input?.focus()

interface AttributeFieldsProps {
  fields: readonly AttributeField[]
  onChange: (fields: AttributeField[]) => void
  /** 名称有问题的那一行。 */
  invalid?: number | undefined
  /** 人物档案里换一种说法。 */
  labels?: { title: string; add: string; remove: string }
}

export function AttributeFields({ fields, onChange, invalid, labels }: AttributeFieldsProps) {
  const { title, add: addLabel, remove: removeLabel } = labels ?? { title: t('结构化字段'), add: t('添加字段'), remove: t('删除这个字段') }
  const [added, setAdded] = useState<number>()
  const addButton = useRef<HTMLButtonElement>(null)
  const update = (id: number, change: Partial<AttributeField>) => onChange(fields.map((field) => (field.id === id ? { ...field, ...change } : field)))
  const add = () => {
    const id = Math.max(-1, ...fields.map((field) => field.id)) + 1
    onChange([...fields, { id, name: '', value: '' }])
    setAdded(id)
  }
  const remove = (id: number) => {
    onChange(fields.filter((field) => field.id !== id))
    addButton.current?.focus()
  }
  return (
    <FormSection title={title}>
      {fields.map(({ id, name, value }) => (
        <FormContent key={id} className="flex items-center gap-2 py-2">
          <Input
            ref={id === added ? focusOnMount : undefined}
            className="w-2/5"
            aria-label={t('名称')}
            placeholder={t('名称')}
            aria-invalid={id === invalid}
            value={name}
            onChange={(event) => update(id, { name: event.target.value })}
          />
          <Input className="flex-1" aria-label={t('值')} placeholder={t('值')} value={value} onChange={(event) => update(id, { value: event.target.value })} />
          <Tooltip content={removeLabel}>
            <Button variant="ghost" size="icon-small" aria-label={removeLabel} onClick={() => remove(id)}>
              <CircleMinus className="icon-14 text-muted-foreground" aria-hidden />
            </Button>
          </Tooltip>
        </FormContent>
      ))}
      <FormContent className="py-2">
        <Button ref={addButton} variant="link" size="inline" onClick={add}>
          {addLabel}
        </Button>
      </FormContent>
    </FormSection>
  )
}
