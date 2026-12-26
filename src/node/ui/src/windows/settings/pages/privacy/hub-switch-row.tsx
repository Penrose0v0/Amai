import { useMutation, useQueryClient } from '@tanstack/react-query'
import { FormContent, FormRow } from '@/components/form'
import { InlineError } from '@/components/states'
import { Switch } from '@/components/ui/choice'
import { errorText } from '@/lib/errors'
import { updateHubSettings, type HubSettingsChange } from '@/lib/hub-settings'
import { t } from '@/lib/i18n'

interface HubSwitchRowProps {
  label: string
  /** 已经保存的值。 */
  checked: boolean
  disabled?: boolean
  change: (checked: boolean) => HubSettingsChange
}

/** 保存在 Hub 上的一个开关：拨动就保存，没有保存成时回到原来的值并说明原因。 */
export function HubSwitchRow({ label, checked, disabled = false, change }: HubSwitchRowProps) {
  const client = useQueryClient()
  const save = useMutation({ mutationFn: (next: boolean) => updateHubSettings(client, change(next)) })
  return (
    <>
      <FormRow label={label}>
        {(control) => <Switch {...control} checked={save.isPending ? save.variables : checked} disabled={disabled || save.isPending} onCheckedChange={(next) => save.mutate(next)} />}
      </FormRow>
      {save.isError ? (
        <FormContent>
          <InlineError error={t('这项设置没有保存：{0}', errorText(save.error))} />
        </FormContent>
      ) : null}
    </>
  )
}
