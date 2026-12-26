import { create } from '@bufbuild/protobuf'
import { useMutation, useQuery, useQueryClient, type QueryClient } from '@tanstack/react-query'
import { useState } from 'react'
import { FormContent, FormRow, FormSection } from '@/components/form'
import { DisclosureLine } from '@/components/list'
import { PrivacyTopicExamples } from '@/components/privacy'
import { ErrorState, LoadingState } from '@/components/states'
import { Button } from '@/components/ui/button'
import { Switch } from '@/components/ui/choice'
import { ConfirmDialog } from '@/components/ui/dialog'
import { Select } from '@/components/ui/menu'
import { ModelAccountService } from '@/gen/amai/v1/model_accounts_pb'
import { PrivacyService, type AccessGrant } from '@/gen/amai/v1/privacy_pb'
import { AssistantReadiness, MemoryModelSettingsSchema, ModelSource, type GetSettingsResponse } from '@/gen/amai/v1/settings_pb'
import { errorText } from '@/lib/errors'
import { formatList } from '@/lib/format'
import { updateHubSettings, useHubSettings } from '@/lib/hub-settings'
import { t } from '@/lib/i18n'
import { modelFailureText } from '@/lib/model-failures'
import { GRANTABLE_LEVELS, privacyLevelName } from '@/lib/privacy'
import { call, invalidate, rpcQuery } from '@/lib/rpc'
import { useChatGPTAccount } from '../model/chatgpt-account'
import { modelLabel, providerName, sendsDataElsewhere, serviceName, trimmed, withChatGPTModel, type ModelConfig } from '../model/config'
import { differs, useDraft } from '../model/draft'
import { ActionRow, type Outcome } from '../model/form-parts'
import { ASSISTANT_SCOPES, NO_ACCESS, assistantAccess, commonAccess, describeAccess, newlySensitive, scopeName, widens, type AssistantAccess } from './access'
import { AssistantModelSection } from './model-section'

interface AssistantModelFormProps {
  /** 每次成功保存之后调用。 */
  onApplied?: () => void
}

/**
 * 助手的模型、可以读取的范围与输入的检查。改动先留在草稿里，保存时才生效；开放 L2、把内容发到别处之前请用户确认。
 *
 * 与 `ModelProviderForm` 一样自带 form，放在 `FormPage` 里。设置的助手页与首次使用引导共用。
 */
export function AssistantModelForm({ onApplied }: AssistantModelFormProps) {
  const hub = useHubSettings()
  const grants = useQuery(rpcQuery(PrivacyService.method.listGrants, {}))
  if (hub.data && grants.data) return <AssistantForm hub={hub.data} grants={grants.data.grants} onApplied={onApplied} />
  const failed = [hub, grants].find(({ isError }) => isError)
  if (!failed) return <LoadingState />
  return (
    <ErrorState
      title={t('无法读取设置')}
      error={failed.error}
      onRetry={() => {
        void hub.refetch()
        void grants.refetch()
      }}
    />
  )
}

/** 助手的一套设置。模型的来源为 UNSPECIFIED 是没有选，助手不可用。 */
interface AssistantConfig {
  model: ModelConfig
  access: AssistantAccess
  screenUserInput: boolean
  cloudAcknowledged: boolean
}

type Submission = Omit<AssistantConfig, 'cloudAcknowledged'>

/** 保存之前要请用户确认的事：把内容发到别处，或让助手读到高敏感的内容。 */
type Confirmation = 'cloud' | 'sensitive'

function savedConfig({ settings }: GetSettingsResponse, grants: readonly AccessGrant[]): AssistantConfig {
  const { memoryModel, assistant } = settings ?? {}
  return {
    // 还没有选时，各项参数从记忆模型里已经填好的开始，省得再填一遍。
    model: assistant?.model ?? { ...(memoryModel ?? create(MemoryModelSettingsSchema)), source: ModelSource.UNSPECIFIED },
    access: assistantAccess(grants),
    screenUserInput: assistant?.screenUserInput ?? true,
    cloudAcknowledged: assistant?.cloudAcknowledged ?? false,
  }
}

function AssistantForm({ hub, grants, onApplied }: AssistantModelFormProps & { hub: GetSettingsResponse; grants: readonly AccessGrant[] }) {
  const client = useQueryClient()
  const saved = savedConfig(hub, grants)
  const model = useDraft<ModelConfig>(saved.model)
  const access = useDraft<AssistantAccess>(saved.access)
  const input = useDraft({ screenUserInput: saved.screenUserInput })
  const [asking, setAsking] = useState<{ about: Confirmation; submission: Submission }>()

  const chatGPT = useChatGPTAccount(model.draft.source === ModelSource.CHATGPT_PLAN)
  const config = withChatGPTModel(model.draft, chatGPT.models.data?.models)

  const save = useMutation({
    /** 返回要先请用户确认的事：这时什么都没有保存。 */
    mutationFn: async ({ submission, confirmed }: { submission: Submission; confirmed?: Confirmation }) => {
      const { model, access } = submission
      const cloud = model.source !== ModelSource.UNSPECIFIED && (await call(ModelAccountService.method.describeMemoryEngine, { model })).engine?.cloud === true
      if (cloud && confirmed !== 'cloud' && !coveredByAcknowledgement(submission, saved)) return 'cloud'
      if (!confirmed && newlySensitive(access, saved.access).length > 0) return 'sensitive'
      // 走到这里，内容会发到别处的都已经确认过：这一次，或者以前。
      await write(client, { ...submission, cloudAcknowledged: cloud }, saved)
      return undefined
    },
    onSuccess: (about, { submission }) => {
      if (about) return setAsking({ about, submission })
      setAsking(undefined)
      model.settle(submission.model)
      access.settle(submission.access)
      input.settle(submission)
      onApplied?.()
    },
  })

  const readiness = hub.assistantStatus?.readiness
  const dirty = changesModel(model.draft, saved.model) || access.dirty || input.dirty
  // 从别处写入的设置可能还没有确认发送范围：没有改动时也要能在这里确认。
  const canSave = !save.isPending && (dirty || readiness === AssistantReadiness.CLOUD_NOT_ACKNOWLEDGED)

  const outcome = (): Outcome => {
    if (save.isPending) return { text: t('正在保存…') }
    if (save.isError) return { text: t('保存配置失败：{0}', errorText(save.error)), failed: true }
    return dirty ? { text: t('有未保存的修改') } : assistantState(hub)
  }

  return (
    <form
      className="flex flex-col gap-5"
      onSubmit={(event) => {
        event.preventDefault()
        if (canSave) save.mutate({ submission: { model: trimmed(config), access: access.draft, screenUserInput: input.draft.screenUserInput } })
      }}
    >
      <AssistantModelSection config={config} onChange={model.change} chatGPT={chatGPT} />
      <AccessSection access={access.draft} onChange={access.change} />
      <FormSection
        title={t('隐私')}
        footer={t('开启时，你输入给助手的内容也会先在本机检查：密钥、令牌一类会被替换，含有密码、验证码等字样的行不会发给模型。屏幕上的文字和检索到的记忆无论这里怎么设置都会检查。')}
      >
        <FormRow label={t('检查我输入的内容')}>
          {(control) => <Switch {...control} checked={input.draft.screenUserInput} onCheckedChange={(screenUserInput) => input.change({ screenUserInput })} />}
        </FormRow>
      </FormSection>
      <FormSection>
        <ActionRow outcome={outcome()}>
          <Button type="submit" size="medium" variant="primary" disabled={!canSave}>
            {t('保存并应用')}
          </Button>
        </ActionRow>
      </FormSection>
      <ConfirmDialog
        open={asking !== undefined}
        onOpenChange={() => setAsking(undefined)}
        title={asking?.about === 'cloud' ? t('使用云端模型？') : t('允许助手读取 L2 高敏感内容？')}
        description={asking && explanation(asking.about, asking.submission, saved)}
        confirmLabel={asking?.about === 'cloud' ? t('确认并应用') : t('允许读取 L2')}
        // 只算确认之后的那一次：框打开时，问要不要确认的那一次可能还没有收尾，锁住的话焦点进不来，Esc 也不管用。
        pending={save.isPending && save.variables.confirmed !== undefined}
        error={save.isError ? t('保存配置失败：{0}', errorText(save.error)) : undefined}
        onConfirm={() => asking && save.mutate({ submission: asking.submission, confirmed: asking.about })}
      />
    </form>
  )
}

function AccessSection({ access, onChange }: { access: AssistantAccess; onChange: (next: Partial<AssistantAccess>) => void }) {
  const [showsExamples, setShowsExamples] = useState(false)
  return (
    <FormSection
      title={t('助手可以读取的内容')}
      footer={t(
        '每一项选一个等级上限：助手只读得到不超过上限的内容，选「禁止访问」就完全读不到。L3、L4 和还没有分类的内容助手读不到，这与外部 Agent 的规则相同，由 Amai 的数据库执行。活动记录和屏幕历史里，内容涉及的每个主题都开放了才读得到。还没有分类的内容会在助手用到时先由记忆模型分类（记忆模型是你确认过的云端模型时）。本机与云端模型使用同一份授权，助手只读，不会修改。',
      )}
    >
      {ASSISTANT_SCOPES.map((scope) => (
        <FormRow key={scope} label={scopeName(scope)}>
          {(control) => (
            <Select
              {...control}
              value={String(access[scope])}
              onValueChange={(level) => onChange({ [scope]: Number(level) })}
              options={[{ value: String(NO_ACCESS), label: t('禁止访问') }, ...GRANTABLE_LEVELS.map((level) => ({ value: String(level), label: privacyLevelName(level) }))]}
            />
          )}
        </FormRow>
      ))}
      <FormContent>
        <DisclosureLine expanded={showsExamples} className="-mx-2.5 -my-1" onClick={() => setShowsExamples(!showsExamples)}>
          {t('各主题的等级示例')}
        </DisclosureLine>
        {showsExamples ? (
          <div className="pt-2">
            <PrivacyTopicExamples />
          </div>
        ) : null}
      </FormContent>
    </FormSection>
  )
}

function changesModel(next: ModelConfig, saved: ModelConfig): boolean {
  if (next.source === ModelSource.UNSPECIFIED && saved.source === ModelSource.UNSPECIFIED) return false
  return differs(next, saved)
}

/** 以前的确认还算不算数：收内容的是同一个服务，助手能读到的也没有变多。 */
function coveredByAcknowledgement({ model, access }: Submission, saved: AssistantConfig): boolean {
  return saved.cloudAcknowledged && sendsDataElsewhere(saved.model) && serviceName(model) === serviceName(saved.model) && !widens(access, saved.access)
}

function explanation(about: Confirmation, { model, access }: Submission, saved: AssistantConfig): string {
  const scopes = newlySensitive(access, saved.access)
  const sensitive =
    scopes.length === 0
      ? undefined
      : t('助手将能读取「{0}」里标为 L2 的内容，例如医疗信息、具体的财务数字、证件号和私人事务。L3 和 L4 的内容仍然读不到。', formatList(scopes.map(scopeName)))
  const cloud =
    about === 'cloud'
      ? t(
          '使用助手时，以下内容会发送给 {0}：你的提问与对话、选中的文字、当前窗口的应用名与屏幕文字、你要求查看屏幕时的截图，以及助手从这些范围读到的内容（括号里是等级上限）：{1}。\n\n只在你使用助手时发送；后台的截图与屏幕理解仍然只在本机进行。之后每次使用不再询问，可以随时在这里换成本机的模型服务。',
          serviceName(model),
          describeAccess(access),
        )
      : undefined
  return [cloud, sensitive].filter(Boolean).join('\n\n')
}

/**
 * 只写改过的部分：别的设备也管理同一份设置与授权。
 *
 * 先收窄授权、再换模型、最后放开新的范围：中途失败时，不会有哪个模型读到用户没有同意给它的内容。
 */
async function write(client: QueryClient, next: AssistantConfig, saved: AssistantConfig): Promise<void> {
  const kept = commonAccess(next.access, saved.access)
  await writeAccess(client, kept, saved.access)
  const paths = [
    ...(changesModel(next.model, saved.model) || next.cloudAcknowledged !== saved.cloudAcknowledged ? ['assistant.model', 'assistant.cloud_acknowledged'] : []),
    ...(next.screenUserInput === saved.screenUserInput ? [] : ['assistant.screen_user_input']),
  ]
  if (paths.length > 0) {
    const { model, cloudAcknowledged, screenUserInput } = next
    const assistant = { cloudAcknowledged, screenUserInput, ...(model.source === ModelSource.UNSPECIFIED ? {} : { model }) }
    await updateHubSettings(client, { paths, settings: { assistant } })
  }
  await writeAccess(client, next.access, kept)
}

async function writeAccess(client: QueryClient, next: AssistantAccess, current: AssistantAccess): Promise<void> {
  if (!differs(next, current)) return
  const ceilings = ASSISTANT_SCOPES.filter((scope) => next[scope] !== NO_ACCESS).map((scope) => ({ scope, maxLevel: next[scope] }))
  await call(PrivacyService.method.syncAssistantGrants, { ceilings })
  // 变更订阅稍后也会让它重读；在这里等到，保存完成时界面已经是新的内容。
  await invalidate(client, PrivacyService.method.listGrants)
}

/** 现在生效的设置能不能用。 */
function assistantState({ settings, assistantStatus }: GetSettingsResponse): Outcome {
  const model = settings?.assistant?.model
  if (!model) return { text: t('尚未选择 Agent 模型') }
  switch (assistantStatus?.readiness) {
    case AssistantReadiness.NO_MODEL:
      return { text: t('尚未选择 Agent 模型') }
    case AssistantReadiness.CLOUD_NOT_ACKNOWLEDGED:
      return { text: t('所选模型在云端运行，还没有确认发送范围。点「保存并应用」来确认。'), failed: true }
    case AssistantReadiness.UNAVAILABLE: {
      const service = model.source === ModelSource.CHATGPT_PLAN ? 'ChatGPT' : providerName(model.provider)
      return { text: modelFailureText({ kind: assistantStatus.failureKind, detail: assistantStatus.failureDetail }, service), failed: true }
    }
    default:
      return { text: sendsDataElsewhere(model) ? t('已启用 · 云端 · {0}', modelLabel(model)) : t('已启用 · 本机 · {0}', modelLabel(model)) }
  }
}
