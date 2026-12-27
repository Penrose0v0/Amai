import { useMutation, useQueryClient, type QueryClient } from '@tanstack/react-query'
import { useState } from 'react'
import { FormContent, FormRow, FormSection } from '@/components/form'
import { InlineError } from '@/components/states'
import { Button } from '@/components/ui/button'
import { ConfirmDialog } from '@/components/ui/dialog'
import { Input } from '@/components/ui/input'
import { EmbeddingReadiness, SecretName, type GetSettingsResponse } from '@/gen/amai/v1/settings_pb'
import { errorText } from '@/lib/errors'
import { updateHubSettings, useHubSettings, useSecrets, writeSecret } from '@/lib/hub-settings'
import { t } from '@/lib/i18n'
import { hostOf, isOnDeviceAddress } from '../model/config'
import { useDraft } from '../model/draft'
import { ActionRow, TextRow, type Outcome } from '../model/form-parts'

interface EmbeddingFormProps {
  /** 保存成功或选择不使用之后调用。 */
  onDone?: () => void
}

/**
 * 检索用的向量服务（可选）。服务不在本机时，被检索的内容与问题会发给它：每个地址在保存之前请用户确认一次。
 *
 * 自带 form，放在 `FormPage` 里。设置的助手页与首次使用引导共用。
 */
export function EmbeddingForm({ onDone }: EmbeddingFormProps) {
  const { data: hub, error, refetch } = useHubSettings()
  if (hub) return <ServiceForm hub={hub} onDone={onDone} />
  if (!error) return null
  return (
    <FormSection title={t('检索用的向量服务')}>
      <FormContent>
        <InlineError error={error} onRetry={() => void refetch()} />
      </FormContent>
    </FormSection>
  )
}

interface Service {
  baseUrl: string
  model: string
}

/** 两项都空着就是不使用。 */
const NOT_USED: Service = { baseUrl: '', model: '' }

/** 地址写成 Hub 保存的样子，确认过的地址才能对上。 */
function normalized({ baseUrl, model }: Service): Service {
  return { baseUrl: baseUrl.trim().replace(/\/+$/, ''), model: model.trim() }
}

interface Submission {
  service: Service
  /** 提交时输入框里的内容：保存之后换成 Hub 上的，等待期间又改了的留着。 */
  typed: Service
}

function ServiceForm({ hub, onDone }: EmbeddingFormProps & { hub: GetSettingsResponse }) {
  const client = useQueryClient()
  const { baseUrl = '', model = '', confirmedRemote = '' } = hub.settings?.embedding ?? {}
  const { draft, change, settle } = useDraft<Service>({ baseUrl, model })
  const [typedKey, setTypedKey] = useState('')
  const [unconfirmed, setUnconfirmed] = useState<Submission>()
  const [malformed, setMalformed] = useState(false)
  const storedKey = useSecrets().data?.secrets.find(({ name, isSet }) => name === SecretName.EMBEDDING_API_KEY && isSet)

  const save = useMutation({
    // 密钥不作为参数传给它：参数会留在 TanStack Query 的缓存里。
    mutationFn: ({ service }: Submission) => write(client, service, typedKey.trim()),
    onSuccess: (_, { typed }) => {
      setUnconfirmed(undefined)
      setTypedKey('')
      settle(typed)
      onDone?.()
    },
    gcTime: 0,
  })

  const service = normalized(draft)
  const complete = service.baseUrl !== '' && service.model !== ''
  const submit = () => {
    if (!complete || save.isPending) return
    save.reset()
    const valid = /^https?:\/\/[^/]/i.test(service.baseUrl)
    setMalformed(!valid)
    if (!valid) return
    const submission = { service, typed: draft }
    if (!isOnDeviceAddress(service.baseUrl) && confirmedRemote !== service.baseUrl) setUnconfirmed(submission)
    else save.mutate(submission)
  }

  const failure = save.isError ? t('保存配置失败：{0}', errorText(save.error)) : undefined
  const outcome = (): Outcome => {
    if (malformed) return { text: t('接口地址要以 http:// 或 https:// 开头。'), failed: true }
    if (save.isPending) return { text: t('正在保存…') }
    return failure ? { text: failure, failed: true } : { text: serviceState(hub) }
  }

  return (
    <form
      onSubmit={(event) => {
        event.preventDefault()
        submit()
      }}
    >
      <FormSection
        title={t('检索用的向量服务')}
        footer={t(
          '可选。助手与外部 Agent 检索你的记忆时，有了向量服务，问法与记录的措辞不同、或语言不同时也能找到；没有它或服务暂时不可用时只按关键词检索。支持 OpenAI 兼容的 /embeddings 接口，例如本机的 Ollama、llama.cpp、LM Studio，或 OpenAI。换了模型会自动重建索引。',
        )}
      >
        <TextRow
          label={t('接口地址')}
          value={draft.baseUrl}
          placeholder="http://localhost:11434/v1"
          onChange={(value) => {
            setMalformed(false)
            change({ baseUrl: value })
          }}
        />
        <TextRow label={t('模型')} value={draft.model} placeholder="qwen3-embedding:0.6b" onChange={(value) => change({ model: value })} />
        <FormRow label={t('API Key（可选）')}>
          {(control) => (
            <Input
              {...control}
              type="password"
              className="w-[300px]"
              value={typedKey}
              placeholder={storedKey ? t('已保存 {0}', storedKey.masked) : t('本机服务通常不需要')}
              onChange={(event) => setTypedKey(event.target.value)}
            />
          )}
        </FormRow>
        <ActionRow outcome={outcome()}>
          {baseUrl === '' ? null : (
            <Button
              size="medium"
              disabled={save.isPending}
              onClick={() => {
                setMalformed(false)
                save.mutate({ service: NOT_USED, typed: draft })
              }}
            >
              {t('不使用')}
            </Button>
          )}
          <Button type="submit" size="medium" disabled={!complete || save.isPending}>
            {t('保存')}
          </Button>
        </ActionRow>
      </FormSection>
      <ConfirmDialog
        open={unconfirmed !== undefined}
        onOpenChange={() => setUnconfirmed(undefined)}
        title={t('把检索内容发给远程服务？')}
        description={t(
          '「{0}」不在这台 Mac 上。启用后，助手与外部 Agent 检索时，可以读到的记忆、活动记录与你的问题会发给这个服务计算向量。密码、密钥与标为受保护（L4）的内容不会发送。',
          hostOf(unconfirmed?.service.baseUrl ?? ''),
        )}
        confirmLabel={t('确认并保存')}
        pending={save.isPending}
        error={failure}
        onConfirm={() => unconfirmed && save.mutate(unconfirmed)}
      />
    </form>
  )
}

/** 走到这里，远程的地址都已经确认过。本机的地址 Hub 不看这一项，留着上次确认的没有意义。 */
async function write(client: QueryClient, { baseUrl, model }: Service, key: string): Promise<void> {
  if (baseUrl === '') await writeSecret(client, SecretName.EMBEDDING_API_KEY)
  else if (key !== '') await writeSecret(client, SecretName.EMBEDDING_API_KEY, key)
  await updateHubSettings(client, { paths: ['embedding'], settings: { embedding: { baseUrl, model, confirmedRemote: isOnDeviceAddress(baseUrl) ? '' : baseUrl } } })
}

function serviceState({ settings, embeddingStatus }: GetSettingsResponse): string {
  const model = settings?.embedding?.model ?? ''
  switch (embeddingStatus?.readiness) {
    case EmbeddingReadiness.READY:
      return embeddingStatus.remote ? t('已启用 · 远程 · {0}', model) : t('已启用 · 本机 · {0}', model)
    case EmbeddingReadiness.REMOTE_NOT_CONFIRMED:
      return t('远程服务还没有确认：暂时只按关键词检索')
    default:
      return t('未配置：只按关键词检索')
  }
}
