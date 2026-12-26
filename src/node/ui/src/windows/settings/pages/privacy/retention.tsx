import { useId, useState } from 'react'
import { FormContent, FormRow, FormSection } from '@/components/form'
import { InlineError } from '@/components/states'
import { Button } from '@/components/ui/button'
import { ConfirmDialog } from '@/components/ui/dialog'
import { Input } from '@/components/ui/input'
import { Select } from '@/components/ui/menu'
import type { HostSettings } from '@/gen/amai/v1/settings_pb'
import { errorText } from '@/lib/errors'
import { type HubSettingsChange, useUpdateHubSettings } from '@/lib/hub-settings'
import { t } from '@/lib/i18n'
import { draftDays, isRetentionDays, MAX_RETENTION_DAYS, retentionDraft, shortens, type RetentionDraft } from './retention-draft'

/** 感知数据保留多久。文本与图像分开设置，过期的由 Hub 在后台删除。 */
export function RetentionSection({ settings: { textRetentionDays, imageRetentionDays, storesImages } }: { settings: HostSettings }) {
  return (
    <FormSection
      title={t('保留期限')}
      footer={
        <>
          <p>{t('超过期限的感知文本会在后台自动删除，删除后无法恢复。文本与图像的期限分别设置。')}</p>
          {storesImages ? <p>{t('一条记录的文本到期时，它的图像也一起删除。')}</p> : null}
        </>
      }
    >
      <RetentionRows
        label={t('感知文本')}
        saved={textRetentionDays}
        defaultDays={90}
        change={(days) => ({ paths: ['text_retention_days'], settings: days === undefined ? {} : { textRetentionDays: days } })}
        confirmation={(days) => ({
          title: t('缩短感知文本的保留期限？'),
          description: t('保存之后，早于 {0} 天的感知文本会被自动删除，删除后无法恢复。', days),
          confirmLabel: t('保存并删除更早的文本'),
        })}
      />
      {storesImages ? (
        <RetentionRows
          label={t('图像')}
          saved={imageRetentionDays}
          defaultDays={30}
          change={(days) => ({ paths: ['image_retention_days'], settings: days === undefined ? {} : { imageRetentionDays: days } })}
          confirmation={(days) => ({
            title: t('缩短图像的保留期限？'),
            description: t('保存之后，早于 {0} 天的屏幕画面会被自动删除，删除后无法恢复。这些记录的文本不受影响。', days),
            confirmLabel: t('保存并删除更早的图像'),
          })}
        />
      ) : (
        <FormRow label={t('图像')}>{t('不保存屏幕画面')}</FormRow>
      )}
    </FormSection>
  )
}

interface RetentionRowsProps {
  label: string
  /** 已经保存的天数；undefined 是永久保留。 */
  saved: number | undefined
  /** 从永久改成有期限时先填这么多天。 */
  defaultDays: number
  change: (days: number | undefined) => HubSettingsChange
  confirmation: (days: number) => { title: string; description: string; confirmLabel: string }
}

/** 一类内容的期限。改了要按保存才生效：变短会删掉已有的内容，而且先要再问一次。 */
function RetentionRows({ label, saved, defaultDays, change, confirmation }: RetentionRowsProps) {
  // 没有在改时跟着已经保存的走，别的设备改了也看得到。
  const [draft, setDraft] = useState<RetentionDraft>()
  const [confirming, setConfirming] = useState(false)
  const save = useUpdateHubSettings()
  const form = useId()
  const current = draft ?? retentionDraft(saved, defaultDays)
  const days = draftDays(current)
  const isValid = isRetentionDays(days)

  const edit = (next: Partial<RetentionDraft>) => {
    setDraft({ ...current, ...next })
    save.reset()
  }
  const revert = () => {
    setDraft(undefined)
    save.reset()
  }
  const write = () => save.mutate(change(days), { onSuccess: () => setDraft(undefined) })

  return (
    <>
      <FormRow label={label}>
        <Select
          aria-label={label}
          value={current.forever ? 'forever' : 'limited'}
          onValueChange={(value) => edit({ forever: value === 'forever' })}
          options={[
            { value: 'forever', label: t('永久保留') },
            { value: 'limited', label: t('只保留一段时间') },
          ]}
        />
        {current.forever ? null : (
          <>
            <Input
              form={form}
              inputMode="numeric"
              className="w-16 text-right tabular-nums"
              aria-label={`${label}: ${t('保留天数')}`}
              aria-invalid={!isValid}
              value={current.days}
              onChange={(event) => edit({ days: event.target.value.replace(/\D/g, '') })}
            />
            {t('天')}
          </>
        )}
      </FormRow>
      {isValid ? null : (
        <FormContent>
          <InlineError error={t('保留天数要在 1 到 {0} 之间。', MAX_RETENTION_DAYS)} />
        </FormContent>
      )}
      {save.isError ? (
        <FormContent>
          <InlineError error={t('保留期限没有保存：{0}', errorText(save.error))} />
        </FormContent>
      ) : null}
      {draft && days !== saved ? (
        <FormContent>
          <form
            id={form}
            className="flex justify-end gap-2"
            onSubmit={(event) => {
              event.preventDefault()
              if (!isValid || save.isPending) return
              if (shortens(saved, days)) setConfirming(true)
              else write()
            }}
          >
            <Button disabled={save.isPending} onClick={revert}>
              {t('还原')}
            </Button>
            <Button type="submit" variant="primary" disabled={!isValid || save.isPending}>
              {t('保存')}
            </Button>
          </form>
        </FormContent>
      ) : null}
      {days === undefined ? null : (
        <ConfirmDialog
          {...confirmation(days)}
          open={confirming}
          onOpenChange={setConfirming}
          destructive
          onConfirm={() => {
            setConfirming(false)
            write()
          }}
        />
      )}
    </>
  )
}
