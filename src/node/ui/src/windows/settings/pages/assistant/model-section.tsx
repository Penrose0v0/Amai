import { FormContent, FormRow, FormSection } from '@/components/form'
import { Select } from '@/components/ui/menu'
import { ModelProvider, ModelSource } from '@/gen/amai/v1/settings_pb'
import { useSecrets } from '@/lib/hub-settings'
import { t } from '@/lib/i18n'
import { cn } from '@/lib/utils'
import { ChatGPTModelField } from '../model/chatgpt'
import type { ChatGPTAccess } from '../model/chatgpt-account'
import { ANTHROPIC_MODEL_EXAMPLE, apiKeyName, isApiKeyOptional, sendsDataElsewhere, sourceName, type ModelConfig } from '../model/config'
import { TextRow } from '../model/form-parts'

/** 选择来源的一个选项。用 API Key 的两家分开列，少一步选择。 */
interface Choice {
  id: string
  name: () => string
  config: Partial<ModelConfig> & Pick<ModelConfig, 'source'>
}

const CHOICES: readonly Choice[] = [
  { id: 'none', name: () => t('未选择（助手不可用）'), config: { source: ModelSource.UNSPECIFIED } },
  { id: 'anthropic', name: () => 'Anthropic API Key', config: { source: ModelSource.API_KEY, provider: ModelProvider.ANTHROPIC } },
  { id: 'openai', name: () => t('OpenAI 兼容接口或模型服务'), config: { source: ModelSource.API_KEY, provider: ModelProvider.OPENAI } },
  { id: 'chatgpt', name: () => sourceName(ModelSource.CHATGPT_PLAN), config: { source: ModelSource.CHATGPT_PLAN } },
  { id: 'claude-code', name: () => sourceName(ModelSource.CLAUDE_CODE), config: { source: ModelSource.CLAUDE_CODE } },
]

function choiceOf({ source, provider }: ModelConfig): string {
  if (source === ModelSource.API_KEY) return provider === ModelProvider.OPENAI ? 'openai' : 'anthropic'
  return CHOICES.find(({ config }) => config.source === source)?.id ?? 'none'
}

interface AssistantModelSectionProps {
  config: ModelConfig
  onChange: (next: Partial<ModelConfig>) => void
  chatGPT: ChatGPTAccess
}

/** 助手用的来源与模型名。API Key 与登录和记忆模型共用，在模型页里设置，这里只说明有没有。 */
export function AssistantModelSection({ config, onChange, chatGPT }: AssistantModelSectionProps) {
  const choice = choiceOf(config)
  return (
    <FormSection title={t('Agent 模型')} footer={t('对话、记忆问答和对选中文字的翻译润色都用这个模型。接口地址在本机（localhost）的模型服务不联网；其他服务会收到对话内容。')}>
      <FormRow label={t('来源')}>
        {(control) => (
          <Select
            {...control}
            value={choice}
            onValueChange={(id) => onChange(CHOICES.find((option) => option.id === id)?.config ?? {})}
            options={CHOICES.map(({ id, name }) => ({ value: id, label: name() }))}
          />
        )}
      </FormRow>
      {choice === 'anthropic' ? (
        <TextRow label={t('模型')} value={config.anthropicModel} placeholder={ANTHROPIC_MODEL_EXAMPLE} onChange={(anthropicModel) => onChange({ anthropicModel })} />
      ) : null}
      {choice === 'openai' ? (
        <>
          <TextRow label={t('模型')} value={config.openaiModel} placeholder="gpt-…" onChange={(openaiModel) => onChange({ openaiModel })} />
          <TextRow label={t('接口地址')} value={config.openaiBaseUrl} onChange={(openaiBaseUrl) => onChange({ openaiBaseUrl })} />
        </>
      ) : null}
      {config.source === ModelSource.API_KEY ? <ApiKeyNote config={config} /> : null}
      {choice === 'chatgpt' ? (
        <>
          <FormRow label={t('模型')}>
            {(control) => (
              <ChatGPTModelField {...control} value={config.chatgptModel} models={chatGPT.models.data?.models ?? []} onChange={(chatgptModel) => onChange({ chatgptModel })} />
            )}
          </FormRow>
          <AccountNote ready={chatGPT.account.data?.account?.signedIn} />
        </>
      ) : null}
      {choice === 'claude-code' ? (
        <>
          <TextRow label={t('模型')} value={config.claudeCodeModel} placeholder="opus" onChange={(claudeCodeModel) => onChange({ claudeCodeModel })} />
          <Note>{t('通过本机已登录的 Claude Code 调用，使用订阅额度。')}</Note>
        </>
      ) : null}
    </FormSection>
  )
}

function ApiKeyNote({ config }: { config: ModelConfig }) {
  const secrets = useSecrets().data?.secrets
  const stored = secrets?.some(({ name, isSet }) => name === apiKeyName(config.provider) && isSet)
  if (!isApiKeyOptional(config) || stored) return <AccountNote ready={stored} />
  return (
    <Note>
      {sendsDataElsewhere(config)
        ? t('自定义的接口地址：可以不填 API Key，需要时在「模型」页里填写。')
        : t('本机的模型服务：内容不会离开这台 Mac，可以不填 API Key。')}
    </Note>
  )
}

/** `ready` 为 undefined 是还不知道：什么都不说，不能误报没有设置。 */
function AccountNote({ ready }: { ready: boolean | undefined }) {
  if (ready === undefined) return null
  if (ready) return <Note>{t('使用「模型」页里已设置的账户。')}</Note>
  return <Note warning>{t('还没有设置账户：请先在「模型」页的记忆模型里填写 API Key 或登录。')}</Note>
}

function Note({ warning = false, children }: { warning?: boolean; children: string }) {
  return <FormContent className={cn('text-callout', warning ? 'text-warning' : 'text-muted-foreground')}>{children}</FormContent>
}
