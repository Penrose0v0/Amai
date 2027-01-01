import { t } from '@/lib/i18n'
import { AgentSetup } from '@/windows/settings/pages/assistant/agent-setup'
import { StepPage } from '../step-page'

/** 直接下一步就是不启用，之后随时可以在设置里启用。 */
export function AssistantStep() {
  return (
    <StepPage
      title={t('Amai Agent（可选）')}
      subtitle={t(
        'Amai Agent 是你的个人助手：能看到你正在看的内容、使用你的记忆，并替你完成任务。现在不想启用可以直接下一步，之后在设置的「助手」里随时启用。',
      )}
    >
      <AgentSetup />
    </StepPage>
  )
}
