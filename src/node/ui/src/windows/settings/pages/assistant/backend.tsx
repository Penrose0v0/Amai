import type { MessageInitShape } from '@bufbuild/protobuf'
import { useState } from 'react'
import { ExternalLink } from '@/components/external-link'
import { FormContent, FormRow, FormSection } from '@/components/form'
import { InlineError } from '@/components/states'
import { Button } from '@/components/ui/button'
import { ConfirmDialog } from '@/components/ui/dialog'
import { Spinner } from '@/components/ui/feedback'
import { Input } from '@/components/ui/input'
import { Select } from '@/components/ui/menu'
import {
  AgentService,
  type AgentSettingsChangeSchema,
  AgentStatus,
  BackendLogin,
  type AgentBackend, type AgentProblem, type AgentSettings, type AgentState, type BackendSetup } from '@/gen/amai/node/v1/agent_pb'
import { agentProblemText, backendName } from '@/lib/agent'
import { t } from '@/lib/i18n'
import { useDraft } from '../model/draft'
import { useAgentAction, type AgentAction } from './agent-action'

/** Agent 做事之前问到什么程度。用户在 Agent 自己的配置里可以写成别的，照原样显示。 */
const PERMISSIONS: readonly { value: string; name: () => string }[] = [
  { value: 'approve-reads', name: () => t('读取直接允许，其余先问我') },
  { value: 'approve-reads+edit', name: () => t('在工作目录里修改文件也直接允许') },
  { value: 'approve-all', name: () => t('全部直接允许') },
  { value: 'deny-all', name: () => t('只对话，不做事') },
]

interface AgentBackendSectionProps {
  agent: AgentState
  settings: AgentSettings
  /** 最近一次操作没有做成的原因，由这一节说明时才给出。 */
  problem: AgentProblem | undefined
  onAct: () => void
}

/** Agent 用什么思考和执行、登录了没有、做事之前问到什么程度。都是 Agent 那台机器上的设置，改了立即生效。 */
export function AgentBackendSection({ agent, settings, problem, onAct }: AgentBackendSectionProps) {
  const action = useAgentAction(onAct)
  const [allowingAll, setAllowingAll] = useState(false)
  const { changing, backendSetup } = agent
  const disabled = changing !== undefined || agent.status !== AgentStatus.CONNECTED
  const name = changing?.defaultBackend ?? settings.defaultBackend
  const backend = settings.backends.find((one) => one.name === name)
  const permissions = changing?.permissions ?? settings.permissions
  const change = (next: MessageInitShape<typeof AgentSettingsChangeSchema>, onDone?: () => void) =>
    action.run(AgentService.method.changeAgentSettings, { change: next }, ({ problem }) => {
      if (!problem) onDone?.()
    })

  return (
    <FormSection
      title={t('执行层')}
      footer={t('Amai Agent 用这里选的工具思考和执行任务，用的是它自己的登录，不影响你平时在终端里用的。对话、屏幕上下文和读到的记忆会发送给它的模型服务。')}
    >
      <FormRow label={t('使用')}>
        {(control) => (
          <Select
            {...control}
            value={name}
            disabled={disabled}
            onValueChange={(next) => change({ defaultBackend: next })}
            options={settings.backends.map((one) => ({ value: one.name, label: backendName(one.name) }))}
          />
        )}
      </FormRow>
      <FormRow label={t('账户')}>
        {backendSetup ? (
          <>
            <Spinner />
            <Button onClick={() => action.run(AgentService.method.cancelBackendSetup, {})}>{t('取消')}</Button>
          </>
        ) : backend ? (
          <Account backend={backend} disabled={disabled} onSetUp={() => action.run(AgentService.method.setUpBackend, { backend: name })} />
        ) : null}
      </FormRow>
      {backendSetup ? <SetupProgress setup={backendSetup} action={action} /> : null}
      <ModelRow
        // 换了执行层，没有保存的模型名就不再有意义。
        key={name}
        saved={(changing?.modelBackend === name ? changing.model : undefined) ?? backend?.model ?? ''}
        disabled={disabled}
        onSave={(model, onSaved) => change({ model, modelBackend: name }, onSaved)}
      />
      <FormRow label={t('做事之前')} description={t('用于新的对话')}>
        {(control) => (
          <Select
            {...control}
            value={permissions}
            disabled={disabled}
            onValueChange={(next) => (next === 'approve-all' ? setAllowingAll(true) : change({ permissions: next }))}
            options={[
              ...PERMISSIONS.map((one) => ({ value: one.value, label: one.name() })),
              ...(permissions === '' || PERMISSIONS.some(({ value }) => value === permissions) ? [] : [{ value: permissions, label: permissions }]),
            ]}
          />
        )}
      </FormRow>
      {problem || action.error ? (
        <FormContent>
          <InlineError error={problem ? agentProblemText(problem) : action.error} />
        </FormContent>
      ) : null}
      <ConfirmDialog
        open={allowingAll}
        onOpenChange={setAllowingAll}
        title={t('全部直接允许？')}
        description={t('Agent 在「{0}」上运行任何命令、修改或删除任何文件之前都不再问你。操作其他设备仍然按「设备操控」里的授权。', settings.machine)}
        confirmLabel={t('全部直接允许')}
        destructive
        onConfirm={() => {
          setAllowingAll(false)
          change({ permissions: 'approve-all' })
        }}
      />
    </FormSection>
  )
}

function Account({ backend: { name, installed, login }, disabled, onSetUp }: { backend: AgentBackend; disabled: boolean; onSetUp: () => void }) {
  return (
    <>
      <span role="status">{installed ? <LoginState login={login} /> : <span className="text-warning">{t('还没有安装')}</span>}</span>
      {/* Pi 只能在它自己的界面里登录。 */}
      {installed && name === 'pi' ? null : (
        <Button disabled={disabled} onClick={onSetUp}>
          {!installed ? t('安装并登录…') : login === BackendLogin.OWN ? t('重新登录…') : t('登录…')}
        </Button>
      )}
    </>
  )
}

function LoginState({ login }: { login: BackendLogin }) {
  switch (login) {
    case BackendLogin.OWN:
      return t('已登录')
    case BackendLogin.SHARED:
      return t('使用这台机器上已有的登录')
    case BackendLogin.NONE:
      return <span className="text-warning">{t('还没有登录')}</span>
    default:
      return t('用到时才知道')
  }
}

/** 安装与登录进行到哪里。登录在浏览器里完成：页面 Node 已经打开过一次，这里可以再打开。 */
function SetupProgress({ setup: { progress, pageUrl, pageCode, asksForCode }, action }: { setup: BackendSetup; action: AgentAction }) {
  const [code, setCode] = useState('')
  if (pageUrl === '') {
    return (
      <FormContent>
        <p role="status" className="line-clamp-2 text-callout [overflow-wrap:anywhere] text-muted-foreground">
          {progress || t('正在准备…')}
        </p>
      </FormContent>
    )
  }
  return (
    <>
      <FormRow label={t('在浏览器里完成登录')} description={pageCode === '' ? undefined : <span className="select-text">{t('在页面里输入这个码：{0}', pageCode)}</span>}>
        <ExternalLink href={pageUrl}>{t('打开登录页面')}</ExternalLink>
      </FormRow>
      {asksForCode ? (
        <FormContent>
          <form
            className="flex items-center gap-2"
            onSubmit={(event) => {
              event.preventDefault()
              if (code.trim() === '') return
              setCode('')
              action.run(AgentService.method.submitBackendCode, { code: code.trim() })
            }}
          >
            <Input aria-label={t('页面给出的码（没有就不用填）')} placeholder={t('页面给出的码（没有就不用填）')} value={code} onChange={(event) => setCode(event.target.value)} />
            <Button type="submit" size="medium" disabled={code.trim() === ''}>
              {t('提交')}
            </Button>
          </form>
        </FormContent>
      ) : null}
    </>
  )
}

function ModelRow({ saved, disabled, onSave }: { saved: string; disabled: boolean; onSave: (model: string, onSaved: () => void) => void }) {
  const { draft, dirty, change, settle } = useDraft({ model: saved })
  return (
    <FormRow label={t('模型')}>
      {(control) => (
        <form
          className="flex items-center gap-2"
          onSubmit={(event) => {
            event.preventDefault()
            // 没有存成的留在输入框里，可以再试。
            if (dirty && !disabled) onSave(draft.model.trim(), () => settle(draft))
          }}
        >
          <Input {...control} className="w-[220px]" value={draft.model} placeholder={t('默认')} disabled={disabled} onChange={(event) => change({ model: event.target.value })} />
          {dirty ? (
            <Button type="submit" size="medium" disabled={disabled}>
              {t('保存模型')}
            </Button>
          ) : null}
        </form>
      )}
    </FormRow>
  )
}
