import { create } from '@bufbuild/protobuf'
import { useMutation, useQueryClient } from '@tanstack/react-query'
import { useState } from 'react'
import { FormRow, FormSection } from '@/components/form'
import { ErrorState, LoadingState } from '@/components/states'
import { Button } from '@/components/ui/button'
import { ConfirmDialog } from '@/components/ui/dialog'
import { Select } from '@/components/ui/menu'
import { ModelAccountService } from '@/gen/amai/v1/model_accounts_pb'
import { type GetSettingsResponse, MemoryModelSettingsSchema, ModelSource } from '@/gen/amai/v1/settings_pb'
import { errorText } from '@/lib/errors'
import { updateHubSettings, useHubSettings, useSecrets } from '@/lib/hub-settings'
import { t } from '@/lib/i18n'
import { modelFailureText } from '@/lib/model-failures'
import { call } from '@/lib/rpc'
import { ApiKeySections } from './api-key'
import { ChatGPTSections } from './chatgpt'
import { useChatGPTAccount } from './chatgpt-account'
import { ClaudeCodeSections } from './claude-code'
import {
  MODEL_SOURCES,
  apiKeyName,
  isApiKeyOptional,
  modelLabel,
  privacyNote,
  providerName,
  sendsDataElsewhere,
  serviceName,
  sourceName,
  trimmed,
  withChatGPTModel,
  type ModelConfig,
} from './config'
import { useDraft } from './draft'
import { ActionRow, MoreInfo, type Outcome } from './form-parts'

interface ModelProviderFormProps {
  /** 不预选来源，也不显示"当前生效"：引导里由用户自己选定，已有的配置或缺省值看起来会像是替用户选好了。 */
  requiresChoice?: boolean
  /** 保存模型的同时开启记忆生成：引导里选好模型就是要用它。设置页里开关单独控制。 */
  enablesGeneration?: boolean
  /** 每次成功保存之后调用。 */
  onApplied?: () => void
}

/**
 * 「记忆模型」：选择来源、填写参数、测试连接，把内容发到别处的来源在保存之前请用户确认发送范围。
 *
 * 由几个 `FormSection` 组成，外面套一个 form（回车即保存）：放在 `FormPage` 里，不要放进另一个 form。
 * 设置的模型页与首次使用引导共用。
 */
export function ModelProviderForm(props: ModelProviderFormProps) {
  const hub = useHubSettings()
  if (hub.data) return <ProviderForm hub={hub.data} {...props} />
  if (hub.isPending) return <LoadingState />
  return <ErrorState title={t('无法读取设置')} error={hub.error} onRetry={() => void hub.refetch()} />
}

interface Submission {
  config: ModelConfig
  /** 用户刚刚确认过发送范围的引擎（主体名）。 */
  confirmedEngine?: string
}

function ProviderForm({ hub, requiresChoice = false, enablesGeneration = false, onApplied }: ModelProviderFormProps & { hub: GetSettingsResponse }) {
  const client = useQueryClient()
  const secrets = useSecrets()
  const saved: ModelConfig = hub.settings?.memoryModel ?? create(MemoryModelSettingsSchema)
  const { draft, change, settle } = useDraft<ModelConfig>(saved)
  const [chosen, setChosen] = useState(false)
  const [typedKey, setTypedKey] = useState('')
  const [unconfirmed, setUnconfirmed] = useState<Required<Submission>>()

  const chatGPT = useChatGPTAccount(draft.source === ModelSource.CHATGPT_PLAN)
  const config = withChatGPTModel(draft, chatGPT.models.data?.models)
  const needsChoice = !chosen && (requiresChoice || saved.source === ModelSource.UNSPECIFIED)

  const save = useMutation({
    /** 返回还没有确认过发送范围的引擎：这时什么都没有保存，先请用户确认。 */
    mutationFn: async ({ config, confirmedEngine }: Submission) => {
      if (confirmedEngine === undefined) {
        const { engine } = await call(ModelAccountService.method.describeMemoryEngine, { model: config })
        if (engine?.cloud && !engine.confirmed) return engine.principalName
      }
      await updateHubSettings(client, {
        paths: ['memory_model', ...(enablesGeneration ? ['memory_generation_enabled'] : []), ...(confirmedEngine === undefined ? [] : ['confirmed_cloud_engine'])],
        settings: { memoryModel: config, memoryGenerationEnabled: enablesGeneration, ...(confirmedEngine === undefined ? {} : { confirmedCloudEngine: confirmedEngine }) },
      })
      return undefined
    },
    onSuccess: (engine, { config }) => {
      if (engine !== undefined) return setUnconfirmed({ config, confirmedEngine: engine })
      setUnconfirmed(undefined)
      settle(config)
      onApplied?.()
    },
  })
  const test = useMutation({
    // 还没有保存的密钥不作为参数传给它：参数会留在 TanStack Query 的缓存里。
    mutationFn: async () => (await call(ModelAccountService.method.testModelConnection, { model: trimmed(config), apiKey: typedKey.trim() })).result,
    gcTime: 0,
  })

  const choosingModel = config.source === ModelSource.CHATGPT_PLAN && config.chatgptModel === '' && chatGPT.models.isFetching
  const busy = save.isPending || test.isPending || chatGPT.busy || choosingModel

  const selectSource = (source: ModelSource) => {
    setChosen(true)
    change({ source })
    save.reset()
    test.reset()
  }

  const outcome = (): Outcome | undefined => {
    if (test.isPending) return { text: t('正在测试…') }
    if (test.isError) return { text: t('连接失败：{0}', errorText(test.error)), failed: true }
    if (test.data?.case === 'success') return { text: t('连接成功：{0}，用量 {1} / {2} token', test.data.value.model, test.data.value.inputTokens, test.data.value.outputTokens) }
    if (test.isSuccess) return { text: t('连接失败：{0}', modelFailureText(test.data?.value ?? { kind: 'invalid_response' }, providerName(config.provider))), failed: true }
    if (save.isError) return { text: t('保存配置失败：{0}', errorText(save.error)), failed: true }
    if (save.isSuccess && save.data === undefined) return { text: t('已应用：{0}', modelLabel(saved)) + missing() }
    return undefined
  }
  /** 已经保存，但还差一步才能用。补上之后这句说明自己消失。 */
  const missing = () => {
    const hasKey = secrets.data?.secrets.some(({ name, isSet }) => name === apiKeyName(saved.provider) && isSet)
    if (saved.source === ModelSource.API_KEY && !isApiKeyOptional(saved) && hasKey === false) {
      return t('。注意：尚未保存 {0} API Key，暂时无法生成记忆。', providerName(saved.provider))
    }
    if (saved.source !== ModelSource.CHATGPT_PLAN) return ''
    if (chatGPT.account.data?.account?.signedIn === false) return t('。注意：尚未登录 ChatGPT，暂时无法生成记忆。')
    return saved.chatgptModel === '' ? t('。注意：尚未选择模型。') : ''
  }

  const service = serviceName(config)
  return (
    <form
      className="flex flex-col gap-5"
      onSubmit={(event) => {
        event.preventDefault()
        if (busy || needsChoice) return
        test.reset()
        save.mutate({ config: trimmed(config) })
      }}
    >
      <FormSection title={t('记忆模型')} footer={t('Amai 用这个模型把屏幕记录整理成活动记录与长期记忆，并给内容划分隐私等级。屏幕记录本身不经过模型，没有选模型时也照常保存。')}>
        <FormRow label={t('来源')}>
          {(control) => (
            <Select
              {...control}
              value={needsChoice ? '' : String(config.source)}
              placeholder={t('请选择')}
              onValueChange={(value) => selectSource(Number(value))}
              options={MODEL_SOURCES.map((source) => ({ value: String(source), label: sourceName(source) }))}
            />
          )}
        </FormRow>
      </FormSection>

      {needsChoice ? null : (
        <>
          {config.source === ModelSource.API_KEY ? <ApiKeySections config={config} onChange={change} typedKey={typedKey} onTypedKeyChange={setTypedKey} /> : null}
          {config.source === ModelSource.CHATGPT_PLAN ? <ChatGPTSections config={config} onChange={change} access={chatGPT} /> : null}
          {config.source === ModelSource.CLAUDE_CODE ? <ClaudeCodeSections config={config} onChange={change} /> : null}

          <FormSection
            footer={
              sendsDataElsewhere(config) ? (
                <p>
                  {t('生成记忆时，屏幕上的文字、窗口标题与应用名，以及已有的活动记录与记忆，会发送给 {0}。密码、密钥与密码管理器里的内容不会发送。', service)}
                  <MoreInfo label={t('详细说明')}>{privacyNote(service)}</MoreInfo>
                </p>
              ) : (
                t('接口地址在这台 Mac 上：所有内容都在本机处理，不会发送到其他服务。')
              )
            }
          >
            {requiresChoice ? null : (
              <FormRow label={t('当前生效')}>
                <span className="max-w-[400px] [overflow-wrap:anywhere]">{modelLabel(saved)}</span>
              </FormRow>
            )}
            <ActionRow outcome={outcome()}>
              {/* Claude Code 没有单独的测试：上面的检测已经说明能不能用。 */}
              {config.source === ModelSource.CLAUDE_CODE ? null : (
                <Button
                  size="medium"
                  disabled={busy}
                  onClick={() => {
                    save.reset()
                    test.mutate()
                  }}
                >
                  {t('测试连接')}
                </Button>
              )}
              <Button type="submit" size="medium" variant="primary" disabled={busy}>
                {t('保存并应用')}
              </Button>
            </ActionRow>
          </FormSection>
        </>
      )}

      <ConfirmDialog
        open={unconfirmed !== undefined}
        onOpenChange={() => setUnconfirmed(undefined)}
        title={t('把屏幕文字发给 {0}？', unconfirmed ? serviceName(unconfirmed.config) : '')}
        description={privacyNote(unconfirmed ? serviceName(unconfirmed.config) : '')}
        confirmLabel={t('确认并应用')}
        // 只算确认之后的那一次：框打开时，问要不要确认的那一次可能还没有收尾，锁住的话焦点进不来，Esc 也不管用。
        pending={save.isPending && save.variables.confirmedEngine !== undefined}
        error={save.isError ? t('保存配置失败：{0}', errorText(save.error)) : undefined}
        onConfirm={() => unconfirmed && save.mutate(unconfirmed)}
      />
    </form>
  )
}
