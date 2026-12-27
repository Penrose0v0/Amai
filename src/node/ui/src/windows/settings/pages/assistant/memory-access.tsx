import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query'
import { CircleCheck } from 'lucide-react'
import { useState } from 'react'
import { FormContent, FormRow, FormSection } from '@/components/form'
import { DisclosureLine } from '@/components/list'
import { PrivacyTopicExamples } from '@/components/privacy'
import { InlineError } from '@/components/states'
import { Button } from '@/components/ui/button'
import { ConfirmDialog } from '@/components/ui/dialog'
import { Spinner } from '@/components/ui/feedback'
import { Select } from '@/components/ui/menu'
import { AgentService, AgentStatus, MemoryLinkStatus, type AgentSettings, type AgentState, type GetMemoryAccessResponse, type MemoryLink } from '@/gen/amai/node/v1/agent_pb'
import { agentProblemText, backendName } from '@/lib/agent'
import { errorText } from '@/lib/errors'
import { formatList } from '@/lib/format'
import { t } from '@/lib/i18n'
import { useNodeStatus } from '@/lib/node-status'
import { GRANTABLE_LEVELS, privacyLevelName } from '@/lib/privacy'
import { call, invalidate, rpcQuery } from '@/lib/rpc'
import { differs, useDraft } from '../model/draft'
import { accessOf, ASSISTANT_SCOPES, ceilingsOf, describeAccess, newlySensitive, NO_ACCESS, scopeName, widens, type AssistantAccess } from './access'
import { useAgentAction } from './agent-action'

interface AgentMemorySectionProps {
  agent: AgentState
  settings: AgentSettings
}

/** Agent 能从 Amai 读到哪些个人记忆：每个范围一个等级上限，与其他外部 Agent 同一套授权。 */
export function AgentMemorySection({ agent, settings }: AgentMemorySectionProps) {
  const { data, error, refetch } = useQuery(rpcQuery(AgentService.method.getMemoryAccess, {}))
  const hub = useNodeStatus()?.hub
  return (
    <FormSection
      title={t('个人记忆')}
      footer={
        <>
          <p>{t('每一项选一个等级上限：Agent 只读得到不超过上限的内容，选「禁止访问」就完全读不到。L3、L4 和还没有分类的内容它读不到，也不能修改你的记忆。')}</p>
          {hub?.remote ? <p>{t('授权保存在「{0}」上，对连接它的所有设备生效。', hub.name)}</p> : null}
        </>
      }
    >
      <LinkStatus link={agent.memory} />
      {data ? <AccessForm agent={agent} settings={settings} saved={data} /> : null}
      {!data && error ? (
        <FormContent>
          <InlineError error={error} onRetry={() => void refetch()} />
        </FormContent>
      ) : null}
    </FormSection>
  )
}

function LinkStatus({ link }: { link: MemoryLink | undefined }) {
  const action = useAgentAction()
  const status = link?.status ?? MemoryLinkStatus.UNSPECIFIED
  return (
    <>
      <FormRow label={t('状态')} description={status === MemoryLinkStatus.FAILED && link?.error ? <span className="select-text">{link.error}</span> : undefined}>
        <span role="status">
          <LinkStatusText status={status} tools={link?.tools ?? 0} />
        </span>
        {status === MemoryLinkStatus.FAILED ? (
          <Button disabled={link?.working || action.pending} onClick={() => action.run(AgentService.method.reconnectMemory, {})}>
            {t('重新连接')}
          </Button>
        ) : null}
      </FormRow>
      {action.error ? (
        <FormContent>
          <InlineError error={action.error} />
        </FormContent>
      ) : null}
    </>
  )
}

function LinkStatusText({ status, tools }: { status: MemoryLinkStatus; tools: number }) {
  switch (status) {
    case MemoryLinkStatus.OFF:
      return t('还没有连接')
    case MemoryLinkStatus.OWN:
      return t('它用自己的配置连接着 Amai；保存之后改用这里的授权')
    case MemoryLinkStatus.CONNECTED:
      return (
        <span className="flex items-center gap-1.5 text-success">
          <CircleCheck className="icon-14" aria-hidden />
          {t('已连接，可以使用 {0} 个工具', tools)}
        </span>
      )
    case MemoryLinkStatus.FAILED:
      return <span className="text-warning">{t('Agent 连不上 Amai')}</span>
    default:
      return t('Agent 连上之后才知道')
  }
}

function AccessForm({ agent, settings, saved: { ceilings, suggestion } }: AgentMemorySectionProps & { saved: GetMemoryAccessResponse }) {
  const client = useQueryClient()
  const { memory } = agent
  const connected = memory?.status === MemoryLinkStatus.CONNECTED
  const saved = accessOf(ceilings)
  const { draft, change, settle } = useDraft(ceilings.length === 0 && !connected ? accessOf(suggestion) : saved)
  const [asking, setAsking] = useState(false)
  const [showsExamples, setShowsExamples] = useState(false)

  const apply = useMutation({
    mutationFn: async (access: AssistantAccess) => {
      const { problem } = await call(AgentService.method.applyMemoryAccess, { ceilings: ceilingsOf(access) })
      // 授权可能已经存下，只是 Agent 没有连过来：不论哪一种，都以 Hub 上的为准。
      await invalidate(client, AgentService.method.getMemoryAccess)
      if (!problem) settle(access)
      return problem
    },
    onSuccess: () => setAsking(false),
  })

  const working = apply.isPending || memory?.working === true
  const unsaved = differs(draft, saved)
  const canSave = !working && agent.status === AgentStatus.CONNECTED && (unsaved || !connected)

  return (
    <form
      className="divide-y divide-border"
      onSubmit={(event) => {
        event.preventDefault()
        if (!canSave) return
        apply.reset()
        if (widens(draft, saved) || !connected) setAsking(true)
        else apply.mutate(draft)
      }}
    >
      {ASSISTANT_SCOPES.map((scope) => (
        <FormRow key={scope} label={scopeName(scope)}>
          {(control) => (
            <Select
              {...control}
              value={String(draft[scope])}
              onValueChange={(level) => change({ [scope]: Number(level) })}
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
      <FormContent className="flex items-center gap-3">
        <div className="min-w-0 flex-1">
          {working ? <Spinner aria-label={t('正在保存…')} /> : null}
          {!working && (apply.error ?? memory?.problem) ? <InlineError error={apply.error ?? agentProblemText(memory!.problem!)} /> : null}
          {!working && !apply.error && !memory?.problem && unsaved ? <p className="text-callout text-muted-foreground">{t('有未保存的修改')}</p> : null}
        </div>
        <Button type="submit" size="medium" variant="primary" disabled={!canSave}>
          {t('保存并应用')}
        </Button>
      </FormContent>
      <ConfirmDialog
        open={asking}
        onOpenChange={setAsking}
        title={t('允许 Amai Agent 读取你的个人记忆？')}
        description={consent(draft, saved, { backend: settings.defaultBackend, opensNetwork: memory?.opensNetwork === true })}
        confirmLabel={t('允许')}
        pending={apply.isPending}
        error={apply.error ? errorText(apply.error) : undefined}
        onConfirm={() => apply.mutate(draft)}
      />
    </form>
  )
}

/** 内容会去哪里，说清楚再让用户决定。 */
function consent(next: AssistantAccess, saved: AssistantAccess, { backend, opensNetwork }: { backend: string; opensNetwork: boolean }): string {
  const sensitive = newlySensitive(next, saved)
  return [
    t(
      '需要时，Agent 会读取这些内容（括号里是等级上限）：{0}。读到的内容会发送给 {1} 的模型服务，也可能写进 Agent 自己的对话记录。',
      describeAccess(next),
      backendName(backend),
    ),
    sensitive.length > 0 && t('「{0}」开放到了 L2，例如医疗信息、具体的财务数字、证件号和私人事务。', formatList(sensitive.map(scopeName))),
    opensNetwork && t('这台 Mac 会开始接受来自网络的连接，Agent 才能连过来；没有令牌或没有配对的设备什么也读不到。'),
  ]
    .filter(Boolean)
    .join('\n\n')
}
