/** 助手现在不能用，或有什么没有做成：为什么，以及怎么办。 */
import { useMutation } from '@tanstack/react-query'
import { CircleAlert, Sparkles, TriangleAlert, Unplug, X, type LucideIcon } from 'lucide-react'
import type { ReactNode } from 'react'
import { InlineError } from '@/components/states'
import { Button, type ButtonProps } from '@/components/ui/button'
import { AgentService, type AgentState, AgentStatus } from '@/gen/amai/node/v1/agent_pb'
import { agentProblemText, backendName } from '@/lib/agent'
import { t } from '@/lib/i18n'
import { call } from '@/lib/rpc'
import { dragsPanel, openAssistantSettings } from './panel'
import type { Setup } from './setup'

/** 还没有启用 Amai Agent，或它的执行层还不能用。没有对话时占满整个内容区。 */
export function SetupState({ setup, agent }: { setup: Setup; agent: AgentState | undefined }) {
  const { title, text } = describeSetup(setup)
  return (
    <div className="min-h-0 flex-1 overflow-y-auto">
      <div role="status" {...dragsPanel()} className="flex min-h-full flex-col items-center justify-center px-8 py-3 text-center">
        <Sparkles className="icon-26 text-link [@media(max-height:470px)]:hidden" strokeWidth={1.4} aria-hidden />
        <p className="mt-3.5 text-title3 font-medium">{title}</p>
        <p className="mt-1.5 max-w-[360px] text-callout text-balance text-muted-foreground">{text}</p>
        {/* 刚才没有启用成功的原因。 */}
        {setup.kind === 'disabled' && agent?.problem ? <InlineError error={agentProblemText(agent.problem)} className="mt-3 text-left" /> : null}
        <div className="mt-4 flex flex-wrap justify-center gap-2">
          <SetupActions setup={setup} agent={agent} size="medium" />
        </div>
      </div>
    </div>
  )
}

/** 有对话时放在输入框上面的一条：已经有的内容照常能看。 */
export function SetupNotice({ setup, agent }: { setup: Setup; agent: AgentState | undefined }) {
  return (
    <div role="status" className="flex shrink-0 items-start gap-2 border-t border-border px-4 py-2 text-callout text-muted-foreground">
      <CircleAlert className="relative top-px icon-14 text-warning" aria-hidden />
      <div className="flex min-w-0 flex-wrap gap-x-2.5 gap-y-1">
        <span>{describeSetup(setup).title}</span>
        <SetupActions setup={setup} agent={agent} variant="link" size="inline" className="text-callout" />
      </div>
    </div>
  )
}

function SetupActions({ setup, agent, variant, ...button }: { setup: Setup; agent: AgentState | undefined } & Pick<ButtonProps, 'variant' | 'size' | 'className'>) {
  const enable = useMutation({ mutationFn: () => call(AgentService.method.setAgentEnabled, { enabled: true }) })
  return (
    <>
      {setup.kind === 'disabled' ? (
        <Button {...button} variant={variant ?? 'primary'} disabled={enable.isPending || agent?.working} onClick={() => enable.mutate()}>
          {t('启用')}
        </Button>
      ) : null}
      <Button {...button} variant={variant} onClick={openAssistantSettings}>
        {t('打开设置…')}
      </Button>
    </>
  )
}

function describeSetup(setup: Setup): { title: string; text: string } {
  switch (setup.kind) {
    case 'not set up':
      return {
        title: t('先设置 Amai Agent'),
        text: t('助手由 Amai Agent 驱动：它能看到你正在看的内容、使用你的记忆，并替你完成任务。可以装在这台 Mac 上，也可以连接另一台机器上的。'),
      }
    case 'disabled':
      return { title: t('Amai Agent 已停用'), text: t('记录与记忆照常工作。启用之后就能接着用助手。') }
    case 'backend':
      return {
        title: t('还不能使用 {0}', backendName(setup.backend)),
        text: t('Amai Agent 用它来思考和执行任务，需要先安装并登录。在设置的「助手」里完成。'),
      }
  }
}

/** 连不上 Agent 时一直显示；恢复之后自己消失。 */
export function ConnectionBanner({ agent }: { agent: AgentState | undefined }) {
  const retry = useMutation({ mutationFn: () => call(AgentService.method.retryAgent, {}) })
  const reason = agent?.statusProblem ? agentProblemText(agent.statusProblem) : t('连不上 Amai Agent。它所在的机器可能没有开机、睡眠了，或者不在同一个网络。')
  switch (agent?.status) {
    case AgentStatus.OFFLINE:
      return (
        <Banner icon={Unplug} text={reason}>
          <Button disabled={retry.isPending} onClick={() => retry.mutate()}>
            {t('重试')}
          </Button>
        </Banner>
      )
    case AgentStatus.NEEDS_PAIRING:
      return (
        <Banner icon={TriangleAlert} text={reason}>
          <Button onClick={openAssistantSettings}>{t('打开设置…')}</Button>
        </Banner>
      )
    default:
      return null
  }
}

/** 刚才的操作没有做成。用户看过之后自己关掉，下一次提问也会换掉它。 */
export function Notice({ text, onDismiss }: { text: string; onDismiss: () => void }) {
  return (
    <Banner icon={TriangleAlert} text={text} role="alert">
      <Button variant="ghost" size="icon-small" className="text-muted-foreground" aria-label={t('关闭提示')} title={t('关闭提示')} onClick={onDismiss}>
        <X className="icon-12" aria-hidden />
      </Button>
    </Banner>
  )
}

function Banner({ icon: Icon, text, role = 'status', children }: { icon: LucideIcon; text: string; role?: 'status' | 'alert'; children: ReactNode }) {
  return (
    <div role={role} className="flex shrink-0 items-center gap-2 bg-warning/10 px-4 py-1.5 text-sub">
      <Icon className="icon-13 text-warning" aria-hidden />
      <p className="line-clamp-4 min-w-0 flex-1 wrap-anywhere" title={text}>
        {text}
      </p>
      {children}
    </div>
  )
}
