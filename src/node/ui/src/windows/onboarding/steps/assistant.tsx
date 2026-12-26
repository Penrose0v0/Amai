import { t } from '@/lib/i18n'
import { EmbeddingForm } from '@/windows/settings/pages/assistant/embedding-form'
import { AssistantModelForm } from '@/windows/settings/pages/assistant/model-form'
import { StepPage } from '../step-page'

/** 都可以不选，直接下一步：助手保持不可用，检索只按关键词，之后在设置里再选。 */
export function AssistantStep() {
  return (
    <StepPage
      title={t('设置助手（可选）')}
      subtitle={t(
        '助手可以回答关于你过去活动的问题，也可以对任意应用里选中的文字做翻译、润色和解释。选一个模型，再为记忆的各个主题、活动记录和屏幕历史选择助手最多能读到哪个隐私等级，点「保存并应用」。展开「各主题的等级示例」可以看到每个等级大致包含什么。检索用的向量服务也是可选的。不想现在决定可以直接下一步，之后在设置的「助手」里选择。',
      )}
    >
      <AssistantModelForm />
      <EmbeddingForm />
    </StepPage>
  )
}
