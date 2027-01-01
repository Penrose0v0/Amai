import { CircleCheck } from 'lucide-react'
import { useState } from 'react'
import { FormContent, FormRow, FormSection } from '@/components/form'
import { InlineError } from '@/components/states'
import { Button } from '@/components/ui/button'
import { Switch } from '@/components/ui/choice'
import { ConfirmDialog } from '@/components/ui/dialog'
import { Spinner } from '@/components/ui/feedback'
import { AgentService, AgentStatus, type AgentProblem, type AgentState } from '@/gen/amai/node/v1/agent_pb'
import { agentProblemText } from '@/lib/agent'
import { errorText } from '@/lib/errors'
import { formatList } from '@/lib/format'
import { t } from '@/lib/i18n'
import { useAgentAction, type AgentAction } from './agent-action'
import { AgentPairingDialog } from './pairing'

interface AgentConnectionSectionProps {
  agent: AgentState
  /** 最近一次操作没有做成的原因，由这一节说明时才给出。 */
  problem: AgentProblem | undefined
  onAct: () => void
}

/** 用哪一个 Amai Agent，现在连着没有。 */
export function AgentConnectionSection({ agent, problem, onAct }: AgentConnectionSectionProps) {
  const action = useAgentAction(onAct)
  const chosen = agent.status !== AgentStatus.NOT_SET_UP
  return (
    <FormSection
      title="Amai Agent"
      footer={t('助手由 Amai Agent 驱动：它有自己的长期记忆，能使用 Amai 的个人记忆，也能执行任务。不启用时，记录屏幕与整理记忆照常工作。')}
    >
      {chosen ? <ChosenAgent agent={agent} action={action} onAct={onAct} /> : <Choices agent={agent} action={action} />}
      {problem || action.error ? (
        <FormContent>
          <InlineError error={problem ? agentProblemText(problem) : action.error} />
        </FormContent>
      ) : null}
      {agent.pairing ? <AgentPairingDialog pairing={agent.pairing} /> : null}
    </FormSection>
  )
}

function Choices({ agent, action }: { agent: AgentState; action: AgentAction }) {
  return (
    <>
      {agent.platformSupported ? (
        <FormRow label={t('装在这台 Mac 上')} description={agent.canInstall ? t('在后台运行，登录 macOS 时自动启动。') : t('这个版本的 Amai 没有附带 Amai Agent。')}>
          <Button disabled={!agent.canInstall || agent.working} onClick={() => action.run(AgentService.method.installAgent, {})}>
            {agent.working ? <Spinner className="icon-13" /> : null}
            {t('安装')}
          </Button>
        </FormRow>
      ) : (
        <FormContent className="text-callout text-muted-foreground">{t('这台设备上还不能安装 Amai Agent，要连接另一台机器上的。')}</FormContent>
      )}
      <FormRow label={t('使用另一台机器上的')} description={t('任务在那台机器上执行。它一直开着的话，合上这台 Mac 任务也不会停。')}>
        <Button disabled={agent.working} onClick={() => action.run(AgentService.method.beginAgentPairing, {})}>
          {t('连接…')}
        </Button>
      </FormRow>
    </>
  )
}

function ChosenAgent({ agent, action, onAct }: { agent: AgentState; action: AgentAction; onAct: () => void }) {
  // 没有送到的错误留在确认框里，与其他操作的分开。
  const removal = useAgentAction(onAct)
  const { enabled, working, settings } = agent
  const [removing, setRemoving] = useState(false)
  return (
    <>
      <FormRow label={t('启用')} description={[agent.place, settings?.version].filter(Boolean).join(' · ')}>
        {(control) => (
          <>
            {working ? <Spinner /> : null}
            <Switch {...control} checked={enabled} disabled={working} onCheckedChange={(next) => action.run(AgentService.method.setAgentEnabled, { enabled: next })} />
          </>
        )}
      </FormRow>
      {enabled ? <StatusRow agent={agent} action={action} /> : null}
      {agent.local && settings ? <NetworkRow agent={agent} openToNetwork={agent.changing?.openToNetwork ?? settings.openToNetwork} action={action} /> : null}
      <FormRow label={t('不再使用这个 Agent')}>
        <Button variant="destructive" disabled={working} onClick={() => setRemoving(true)}>
          {t('移除…')}
        </Button>
      </FormRow>
      <ConfirmDialog
        open={removing}
        onOpenChange={setRemoving}
        title={t('不再使用「{0}」上的 Amai Agent？', agent.place)}
        description={t('它读取个人记忆与操作设备的权限会一并收回。它的对话和记忆留在原处，以后可以再连接。')}
        confirmLabel={t('移除')}
        destructive
        pending={removal.pending}
        error={removal.error ? errorText(removal.error) : undefined}
        onConfirm={() => removal.run(AgentService.method.forgetAgent, {}, () => setRemoving(false))}
      />
    </>
  )
}

function StatusRow({ agent: { status, statusProblem }, action }: { agent: AgentState; action: AgentAction }) {
  return (
    <FormRow label={t('状态')} description={statusProblem ? agentProblemText(statusProblem) : undefined}>
      <span role="status" className="flex items-center gap-1.5">
        {status === AgentStatus.CONNECTED ? (
          <span className="flex items-center gap-1.5 text-success">
            <CircleCheck className="icon-14" aria-hidden />
            {t('已连接')}
          </span>
        ) : null}
        {status === AgentStatus.CONNECTING ? (
          <>
            <Spinner />
            {t('正在连接…')}
          </>
        ) : null}
        {status === AgentStatus.OFFLINE ? <span className="text-warning">{t('连不上')}</span> : null}
        {status === AgentStatus.NEEDS_PAIRING ? <span className="text-warning">{t('需要重新配对')}</span> : null}
      </span>
      {status === AgentStatus.OFFLINE ? (
        <Button disabled={action.pending} onClick={() => action.run(AgentService.method.retryAgent, {})}>
          {t('重试')}
        </Button>
      ) : null}
      {status === AgentStatus.NEEDS_PAIRING ? <Button onClick={() => action.run(AgentService.method.beginAgentPairing, {})}>{t('重新配对…')}</Button> : null}
    </FormRow>
  )
}

/** 装在这台设备上的 Agent 接不接受别的设备。开着时给出别处要输入的地址。 */
function NetworkRow({ agent, openToNetwork, action }: { agent: AgentState; openToNetwork: boolean; action: AgentAction }) {
  const addresses = agent.reachableAddresses
  return (
    <FormRow
      label={t('允许其他设备连接')}
      description={
        openToNetwork ? (
          addresses.length > 0 && <span className="select-text">{t('在另一台 Mac 的 Amai 里输入：{0}', formatList(addresses))}</span>
        ) : (
          t('打开后，你的其他设备配对之后也能使用这个 Agent。')
        )
      }
    >
      {(control) => (
        <Switch
          {...control}
          checked={openToNetwork}
          disabled={agent.changing !== undefined || agent.status !== AgentStatus.CONNECTED}
          onCheckedChange={(open) => action.run(AgentService.method.changeAgentSettings, { change: { openToNetwork: open } })}
        />
      )}
    </FormRow>
  )
}
