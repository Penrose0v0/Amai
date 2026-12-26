import { useQuery } from '@tanstack/react-query'
import { useState } from 'react'
import { FormContent, FormRow, FormSection } from '@/components/form'
import { Button } from '@/components/ui/button'
import { Switch } from '@/components/ui/choice'
import { ConfirmDialog } from '@/components/ui/dialog'
import { errorText } from '@/lib/errors'
import { formatDateTime, toDate } from '@/lib/format'
import { useHubSettings, useUpdateHubSettings } from '@/lib/hub-settings'
import { t } from '@/lib/i18n'
import { generationState } from '../../shared/generation-state'
import { hubStatus } from '../../shared/live-status'
import { privacyNote, serviceName } from './config'
import { OutcomeText, type Outcome } from './form-parts'

/**
 * 「记忆生成」：开关与它现在的状态。
 *
 * 发送范围通常在保存记忆模型时一并确认；这里的按钮留给已经在用、却还没有确认的情况（例如从别处写入的设置）。
 */
export function MemoryGenerationSection() {
  const hub = useHubSettings().data
  const status = useQuery(hubStatus())
  const toggle = useUpdateHubSettings()
  const confirm = useUpdateHubSettings()
  const [confirming, setConfirming] = useState(false)
  // 设置读不出来时由下面的记忆模型说明，这里不重复。
  if (!hub?.settings?.memoryModel) return null

  const { memoryModel, memoryGenerationEnabled } = hub.settings
  const engine = hub.memoryEngine
  const service = serviceName(memoryModel)
  const generation = status.data?.memoryGeneration
  const processedUntil = generation?.enabled ? toDate(generation.processedUntil) : undefined
  const outcome = (): Outcome | undefined => {
    if (toggle.isError) return { text: t('保存配置失败：{0}', errorText(toggle.error)), failed: true }
    return confirm.isSuccess ? { text: t('已确认：{0}', service) } : undefined
  }

  return (
    <FormSection
      title={t('记忆生成')}
      footer={
        <>
          <p>{t('开启后，Amai 大约每 20 分钟用下面的记忆模型把新的屏幕记录整理成活动记录，每天结束后整理成长期记忆。关闭后只保存屏幕记录，不调用任何模型。')}</p>
          <OutcomeText outcome={outcome()} />
        </>
      }
    >
      <FormRow label={t('生成活动记录与记忆')}>
        {(control) => (
          <Switch
            {...control}
            checked={toggle.isPending ? toggle.variables.settings.memoryGenerationEnabled : memoryGenerationEnabled}
            disabled={toggle.isPending}
            onCheckedChange={(enabled) => {
              confirm.reset()
              toggle.mutate({ paths: ['memory_generation_enabled'], settings: { memoryGenerationEnabled: enabled } })
            }}
          />
        )}
      </FormRow>
      {generation ? <FormRow label={t('状态')}>{generationState(generation)}</FormRow> : null}
      {processedUntil ? <FormRow label={t('已整理到')}>{formatDateTime(processedUntil)}</FormRow> : null}
      {engine?.cloud && !engine.confirmed ? (
        <FormContent className="flex flex-col items-start gap-2">
          <p className="text-callout text-muted-foreground">
            {t('当前的记忆模型（{0}）还没有确认发送范围：确认之前不会把屏幕文字发给它，只按屏幕记录写不经模型的占位时间线。', service)}
          </p>
          <Button onClick={() => setConfirming(true)}>{t('确认发送范围…')}</Button>
        </FormContent>
      ) : null}
      <ConfirmDialog
        open={confirming}
        onOpenChange={setConfirming}
        title={t('把屏幕文字发给 {0}？', service)}
        description={privacyNote(service)}
        confirmLabel={t('确认')}
        pending={confirm.isPending}
        error={confirm.isError ? t('保存配置失败：{0}', errorText(confirm.error)) : undefined}
        onConfirm={() =>
          engine &&
          confirm.mutate({ paths: ['confirmed_cloud_engine'], settings: { confirmedCloudEngine: engine.principalName } }, { onSuccess: () => setConfirming(false) })
        }
      />
    </FormSection>
  )
}
