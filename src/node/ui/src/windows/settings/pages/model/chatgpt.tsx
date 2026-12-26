import { useQueryClient } from '@tanstack/react-query'
import { FormContent, FormRow, FormSection } from '@/components/form'
import { InlineError } from '@/components/states'
import { Button } from '@/components/ui/button'
import { ConfirmDialog } from '@/components/ui/dialog'
import { Spinner } from '@/components/ui/feedback'
import { Input } from '@/components/ui/input'
import { Select } from '@/components/ui/menu'
import type { ChatGPTModel } from '@/gen/amai/v1/model_accounts_pb'
import { errorText, isCancelled } from '@/lib/errors'
import { t } from '@/lib/i18n'
import { modelErrorText } from '@/lib/model-failures'
import { useNodeStatus } from '@/lib/node-status'
import { cn } from '@/lib/utils'
import { markWelcomed, openUsagePage, type ChatGPTAccess } from './chatgpt-account'
import type { ModelConfig } from './config'
import { EffortRow, OutcomeText, type Outcome } from './form-parts'

interface ChatGPTSectionsProps {
  config: ModelConfig
  onChange: (next: Partial<ModelConfig>) => void
  access: ChatGPTAccess
}

export function ChatGPTSections({ config, onChange, access }: ChatGPTSectionsProps) {
  const account = access.account.data?.account
  const signedIn = account?.signedIn === true
  return (
    <>
      <FormSection
        title={t('ChatGPT 账号')}
        footer={
          <>
            {signedIn ? null : <p>{t('在浏览器中登录 OpenAI 并授权。Amai 看不到你的密码和对话。')}</p>}
            <OutcomeText outcome={accountOutcome(access)} />
          </>
        }
      >
        {account && signedIn ? (
          <>
            <FormRow label={t('账号')}>{account.email || t('ChatGPT 账号')}</FormRow>
            <FormRow label={t('套餐用量')}>
              <span className={cn(!account.planUsageGranted && 'text-warning')}>{account.planUsageGranted ? t('Using ChatGPT plan') : t('未授予，请退出后重新登录并允许')}</span>
            </FormRow>
            <FormContent className="flex justify-end gap-2">
              <Button onClick={() => void openUsagePage()}>{t('Manage usage')}</Button>
              <Button disabled={access.busy} onClick={access.signOut}>
                {t('退出登录')}
              </Button>
            </FormContent>
          </>
        ) : (
          <FormRow label={t('账号')}>
            <SignIn access={access} />
          </FormRow>
        )}
      </FormSection>
      {signedIn ? <ModelSection config={config} onChange={onChange} access={access} /> : null}
      <Welcome access={access} />
    </>
  )
}

function SignIn({ access }: { access: ChatGPTAccess }) {
  const hub = useNodeStatus()?.hub
  // 授权完成后浏览器要回到 Hub 所在的机器：Hub 在别处时只能在那台设备上登录。
  if (hub?.remote) return t('请在「{0}」上的 Amai 里登录', hub.name)
  if (access.account.isPending) return <Spinner aria-label={t('正在读取…')} />
  if (access.account.isError) return <InlineError error={access.account.error} onRetry={() => void access.account.refetch()} />
  if (access.busy) {
    return (
      <>
        <Spinner />
        {t('等待浏览器授权…')}
        <Button onClick={access.cancelSignIn}>{t('取消')}</Button>
      </>
    )
  }
  return <Button onClick={access.signIn}>{t('Continue with ChatGPT')}</Button>
}

function accountOutcome({ latest }: ChatGPTAccess): Outcome | undefined {
  if (!latest) return undefined
  const { action, status, error, revoked } = latest
  if (action === 'sign-in') {
    if (status === 'pending') return { text: t('已在浏览器中打开 OpenAI 授权页面，请完成登录并允许 Amai 使用你的 ChatGPT 套餐。') }
    if (status === 'success') return { text: t('已登录 ChatGPT') }
    return isCancelled(error) ? undefined : { text: t('登录失败：{0}', modelErrorText(error, 'OpenAI')), failed: true }
  }
  if (status === 'error') return { text: errorText(error), failed: true }
  if (status !== 'success') return undefined
  return revoked
    ? { text: t('已退出 ChatGPT 登录并撤销授权') }
    : { text: t('未能确认撤销授权，请到 ChatGPT 设置中断开 Amai。本地令牌已清除。'), failed: true }
}

function ModelSection({ config, onChange, access: { models } }: ChatGPTSectionsProps) {
  const listed = models.data?.models ?? []
  const outcome: Outcome | undefined = models.isError
    ? { text: t('获取模型列表失败：{0}', modelErrorText(models.error, 'OpenAI')), failed: true }
    : models.isSuccess && listed.length === 0
      ? { text: t('没有可用的模型') }
      : undefined
  return (
    <FormSection
      footer={
        <>
          <p>{t('隐私分类、活动记录与长期记忆都使用这里选择的模型。')}</p>
          <OutcomeText outcome={outcome} />
        </>
      }
    >
      <FormRow label={t('模型')}>
        {(control) => (
          <>
            <ChatGPTModelField
              {...control}
              value={config.chatgptModel}
              models={listed}
              placeholder={t('点击刷新获取可用模型')}
              onChange={(chatgptModel) => onChange({ chatgptModel })}
            />
            <Button disabled={models.isFetching} onClick={() => void models.refetch()}>
              {models.isFetching ? <Spinner className="icon-12" /> : null}
              {t('刷新')}
            </Button>
          </>
        )}
      </FormRow>
      <EffortRow value={config.chatgptReasoningEffort} onChange={(chatgptReasoningEffort) => onChange({ chatgptReasoningEffort })} />
    </FormSection>
  )
}

interface ChatGPTModelFieldProps {
  id: string
  value: string
  /** 账号可用的模型；读不到时为空，这时直接填写。 */
  models: readonly ChatGPTModel[]
  placeholder?: string
  onChange: (value: string) => void
}

export function ChatGPTModelField({ value, models, placeholder, onChange, ...control }: ChatGPTModelFieldProps) {
  if (models.length === 0) {
    return <Input {...control} className="w-[260px]" value={value} placeholder={placeholder} onChange={(event) => onChange(event.target.value)} />
  }
  const options = models.map(({ slug, displayName }) => ({ value: slug, label: displayName || slug }))
  // 正在用的模型不在列表里时也列出来：不能因为服务端改了列表就悄悄换成别的。
  if (value !== '' && !options.some((option) => option.value === value)) options.push({ value, label: value })
  return <Select {...control} value={value} onValueChange={onChange} options={options} />
}

/** 第一次用套餐额度登录之后显示一次。这是 OpenAI 对使用 ChatGPT 登录的应用的要求。 */
function Welcome({ access }: { access: ChatGPTAccess }) {
  const client = useQueryClient()
  const account = access.account.data?.account
  const close = () => void markWelcomed(client)
  return (
    <ConfirmDialog
      open={account?.signedIn === true && account.needsWelcome}
      onOpenChange={close}
      title={t("You're using your ChatGPT plan")}
      description={t('Amai 生成记忆的请求会使用你的 ChatGPT 套餐额度。可以在 ChatGPT 设置中查看和管理用量。这与 Amai 自身的任何收费无关。')}
      cancelLabel={t('Got it')}
      confirmLabel={t('Manage usage')}
      onConfirm={() => {
        void openUsagePage()
        close()
      }}
    />
  )
}
