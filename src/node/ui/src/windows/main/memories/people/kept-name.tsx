/** 合并两份档案时共用的部分：合并会发生什么，以及合并之后用哪个名称。 */
import { useId } from 'react'
import { RadioGroup, RadioGroupItem } from '@/components/ui/choice'
import type { PersonRecord } from '@/gen/amai/v1/records_pb'
import { t } from '@/lib/i18n'
import { personTitle } from './person-text'

export const mergeExplanation = (): string =>
  t('合并之后只剩一份档案：另一份的名称与别名成为它的别名，它没有的信息会补上，两边关联的记忆与来源合在一起。合并可以撤销——在保留下来的那份档案的“合并记录”里。')

interface KeptNameChoiceProps {
  people: readonly [PersonRecord, PersonRecord]
  /** 保留的是哪一份。它的名称不变，另一份的名称成为别名。 */
  keptId: string
  onChange: (id: string) => void
  disabled?: boolean
}

export function KeptNameChoice({ people, keptId, onChange, disabled }: KeptNameChoiceProps) {
  const id = useId()
  return (
    <div className="flex flex-col gap-2">
      <p id={id} className="text-callout text-muted-foreground">
        {t('合并之后的名称')}
      </p>
      <RadioGroup aria-labelledby={id} value={keptId} onValueChange={onChange} disabled={disabled}>
        {people.map((person) => (
          <div key={person.id} className="flex items-start gap-2">
            <RadioGroupItem id={`${id}-${person.id}`} value={person.id} className="mt-[1.5px]" />
            <label htmlFor={`${id}-${person.id}`} className="min-w-0 wrap-anywhere">
              {personTitle(person)}
            </label>
          </div>
        ))}
      </RadioGroup>
    </div>
  )
}
