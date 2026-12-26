import { useMutation, useQueryClient } from '@tanstack/react-query'
import type { KeyboardEvent } from 'react'
import { FormRow, FormSection } from '@/components/form'
import { InlineError } from '@/components/states'
import { Button } from '@/components/ui/button'
import { Input } from '@/components/ui/input'
import { Select } from '@/components/ui/menu'
import { ModelProvider } from '@/gen/amai/v1/settings_pb'
import { errorText } from '@/lib/errors'
import { useSecrets, writeSecret } from '@/lib/hub-settings'
import { t } from '@/lib/i18n'
import { isComposing } from '@/lib/platform'
import { ANTHROPIC_EFFORTS, ANTHROPIC_MODEL_EXAMPLE, API_PROVIDERS, apiKeyName, isApiKeyOptional, providerName, type ModelConfig } from './config'
import { EffortRow, OutcomeText, TextRow, type Outcome } from './form-parts'

interface ApiKeySectionsProps {
  config: ModelConfig
  onChange: (next: Partial<ModelConfig>) => void
  /** 输入框里还没有保存的密钥：测试连接时也要用它，所以由表单保管。 */
  typedKey: string
  onTypedKeyChange: (value: string) => void
}

export function ApiKeySections({ config, onChange, typedKey, onTypedKeyChange }: ApiKeySectionsProps) {
  const client = useQueryClient()
  const secrets = useSecrets()
  const { provider } = config
  const secret = apiKeyName(provider)
  const stored = secrets.data?.secrets.find(({ name, isSet }) => name === secret && isSet)
  const key = typedKey.trim()

  const write = useMutation({
    // 密钥不作为参数传给它：参数会留在 TanStack Query 的缓存里。
    mutationFn: (action: 'save' | 'remove') => writeSecret(client, secret, action === 'save' ? key : undefined),
    onSuccess: (_, action) => {
      if (action === 'save') onTypedKeyChange('')
    },
    gcTime: 0,
  })
  const save = () => {
    if (key !== '' && !write.isPending) write.mutate('save')
  }
  /** 在密钥框里按回车是保存密钥，不是提交整个表单。 */
  const saveOnEnter = (event: KeyboardEvent) => {
    if (event.key !== 'Enter' || isComposing(event.nativeEvent)) return
    event.preventDefault()
    save()
  }

  return (
    <>
      <FormSection title="API">
        <FormRow label={t('提供商')}>
          {(control) => (
            <Select
              {...control}
              value={String(provider)}
              onValueChange={(value) => {
                onChange({ provider: Number(value) })
                // 输入到一半的密钥是给另一个提供商的。
                onTypedKeyChange('')
                write.reset()
              }}
              options={API_PROVIDERS.map((id) => ({ value: String(id), label: providerName(id) }))}
            />
          )}
        </FormRow>
        {provider === ModelProvider.OPENAI ? (
          <>
            <TextRow label={t('模型')} value={config.openaiModel} placeholder={t('必填，你账户可用的模型 ID')} onChange={(openaiModel) => onChange({ openaiModel })} />
            <EffortRow value={config.openaiReasoningEffort} onChange={(openaiReasoningEffort) => onChange({ openaiReasoningEffort })} />
            <TextRow label={t('API 地址')} value={config.openaiBaseUrl} onChange={(openaiBaseUrl) => onChange({ openaiBaseUrl })} />
          </>
        ) : (
          <>
            <TextRow label={t('模型')} value={config.anthropicModel} placeholder={ANTHROPIC_MODEL_EXAMPLE} onChange={(anthropicModel) => onChange({ anthropicModel })} />
            <EffortRow value={config.anthropicEffort} options={ANTHROPIC_EFFORTS} onChange={(anthropicEffort) => onChange({ anthropicEffort })} />
          </>
        )}
      </FormSection>
      <FormSection
        title={t('API Key')}
        footer={
          <>
            <p>
              {isApiKeyOptional(config)
                ? t('这个接口地址可以不填 API Key（本机的 Ollama、llama.cpp 等通常不需要）；服务要求时再填。保存在 Amai Hub 的凭据存储中，不留在这台 Mac 上。')
                : t('保存在 Amai Hub 的凭据存储中，不留在这台 Mac 上。')}
            </p>
            {secrets.isError ? <InlineError error={secrets.error} onRetry={() => void secrets.refetch()} /> : null}
            <OutcomeText outcome={keyOutcome(write, providerName(provider))} />
          </>
        }
      >
        {stored ? (
          <FormRow label={t('已保存')}>
            <span>{stored.masked}</span>
            <Button variant="destructive" disabled={write.isPending} onClick={() => write.mutate('remove')}>
              {t('删除')}
            </Button>
          </FormRow>
        ) : null}
        <FormRow label={stored ? t('替换') : t('API Key')}>
          {(control) => (
            <>
              <Input
                {...control}
                type="password"
                className="w-[260px]"
                value={typedKey}
                placeholder={t('粘贴 API Key')}
                onChange={(event) => onTypedKeyChange(event.target.value)}
                onKeyDown={saveOnEnter}
              />
              <Button disabled={key === '' || write.isPending} onClick={save}>
                {t('保存')}
              </Button>
            </>
          )}
        </FormRow>
      </FormSection>
    </>
  )
}

interface KeyWrite {
  status: 'idle' | 'pending' | 'success' | 'error'
  variables: 'save' | 'remove' | undefined
  error: Error | null
}

function keyOutcome({ status, variables, error }: KeyWrite, provider: string): Outcome | undefined {
  const saving = variables === 'save'
  if (status === 'success') return { text: saving ? t('{0} API Key 已保存到 Amai Hub', provider) : t('已删除 {0} API Key', provider) }
  if (status !== 'error') return undefined
  return { text: saving ? t('保存 Key 失败：{0}', errorText(error)) : errorText(error), failed: true }
}
