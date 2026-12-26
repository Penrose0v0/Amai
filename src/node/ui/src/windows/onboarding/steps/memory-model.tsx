import { t } from '@/lib/i18n'
import { ModelProviderForm } from '@/windows/settings/pages/model/provider-form'
import { StepPage } from '../step-page'

/** 与设置里的「模型」是同一个表单。`applied` 是在这次引导里已经保存过：之前不预选来源，由用户自己选定。 */
export function MemoryModelStep({ applied, onApplied }: { applied: boolean; onApplied: () => void }) {
  return (
    <StepPage
      title={t('选择记忆模型')}
      subtitle={t(
        '记忆模型把屏幕记录整理成活动记录和长期记忆。选一个来源，按提示完成设置后点「保存并应用」。现在不想决定可以点「稍后设置」，Amai 会先只保存屏幕记录。',
      )}
    >
      <ModelProviderForm requiresChoice={!applied} enablesGeneration onApplied={onApplied} />
    </StepPage>
  )
}
