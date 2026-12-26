/** 模型、助手与向量服务几个表单共用的小部件。 */
import { Info } from 'lucide-react'
import type { ReactNode } from 'react'
import { FormContent, FormRow } from '@/components/form'
import { InlineError } from '@/components/states'
import { Button } from '@/components/ui/button'
import { Input } from '@/components/ui/input'
import { Popover, PopoverContent, PopoverTrigger, Select } from '@/components/ui/menu'
import { t } from '@/lib/i18n'
import { OPENAI_EFFORTS } from './config'

export interface Outcome {
  text: string
  failed?: boolean
}

/** 上一次操作的结果：失败的显示成警示，成功与进行中的由读屏软件念出来。没有内容时不占地方。 */
export function OutcomeText({ outcome }: { outcome: Outcome | undefined }) {
  return (
    <div className="min-w-0 flex-1 text-left select-text">
      <p role="status" className="text-callout text-muted-foreground">
        {outcome?.failed ? null : outcome?.text}
      </p>
      {outcome?.failed ? <InlineError error={outcome.text} /> : null}
    </div>
  )
}

/** 一组设置的最后一行：左边是上一次操作的结果，右边是按钮。 */
export function ActionRow({ outcome, children }: { outcome: Outcome | undefined; children: ReactNode }) {
  return (
    <FormContent className="flex items-center gap-3">
      <OutcomeText outcome={outcome} />
      <div className="flex shrink-0 gap-2">{children}</div>
    </FormContent>
  )
}

interface TextRowProps {
  label: string
  value: string
  onChange: (value: string) => void
  placeholder?: string
}

export function TextRow({ label, value, onChange, placeholder }: TextRowProps) {
  return (
    <FormRow label={label}>
      {(control) => <Input {...control} className="w-[300px]" value={value} placeholder={placeholder} onChange={(event) => onChange(event.target.value)} />}
    </FormRow>
  )
}

interface EffortRowProps {
  value: string
  onChange: (value: string) => void
  options?: readonly string[]
}

/** 下拉选择的取值不能是空字符串，"不发送"用它代替。 */
const UNSET = 'unset'

export function EffortRow({ value, onChange, options = OPENAI_EFFORTS }: EffortRowProps) {
  // 别处写入的、这里没有列出的取值照样显示，不悄悄换掉。
  const values = options.includes(value) ? options : [...options, value]
  return (
    <FormRow label={t('推理强度')}>
      {(control) => (
        <Select
          {...control}
          value={value || UNSET}
          onValueChange={(next) => onChange(next === UNSET ? '' : next)}
          options={values.map((effort) => ({ value: effort || UNSET, label: effort || t('不发送') }))}
        />
      )}
    </FormRow>
  )
}

/** 说明后面的小按钮，点开看完整的内容。 */
export function MoreInfo({ label, children }: { label: string; children: ReactNode }) {
  return (
    <Popover>
      <PopoverTrigger asChild>
        <Button variant="ghost" size="icon-small" aria-label={label} className="-my-1 ml-0.5 align-middle text-muted-foreground">
          <Info className="icon-13" aria-hidden />
        </Button>
      </PopoverTrigger>
      <PopoverContent className="text-callout whitespace-pre-line select-text">{children}</PopoverContent>
    </Popover>
  )
}
