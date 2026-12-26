/** 助手现在不能用：为什么，以及怎么办。 */
import { useMutation } from '@tanstack/react-query'
import { CircleAlert, Sparkles, Unplug } from 'lucide-react'
import { Button, type ButtonProps } from '@/components/ui/button'
import { Spinner } from '@/components/ui/feedback'
import { KnownPage, NodeService, SettingsPage } from '@/gen/amai/node/v1/node_pb'
import { t } from '@/lib/i18n'
import { call } from '@/lib/rpc'
import { openSettings } from '@/lib/settings-window'
import type { Availability, Remedy } from './availability'
import { dragsPanel } from './panel'

type Unusable = Extract<Availability, { state: 'disconnected' | 'setup' }>

/** 还没有对话时占满整个内容区。 */
export function Unavailable({ availability }: { availability: Unusable }) {
  const connecting = availability.state === 'disconnected' && availability.waiting
  const Icon = availability.state === 'setup' ? Sparkles : Unplug
  return (
    <div className="min-h-0 flex-1 overflow-y-auto">
      <div role="status" {...dragsPanel()} className="flex min-h-full flex-col items-center justify-center px-8 py-3 text-center">
        {connecting ? <Spinner className="icon-22" /> : <Icon className="icon-26 text-muted-foreground" strokeWidth={1.4} aria-hidden />}
        {connecting ? null : <p className="mt-3.5 text-title3 font-medium">{availability.state === 'setup' ? availability.title : t('助手暂时不能用')}</p>}
        <p className="mt-1.5 max-w-[340px] text-callout text-balance text-muted-foreground">{availability.reason}</p>
        <div className="mt-4 flex flex-wrap justify-center gap-2 empty:hidden">
          <Remedies availability={availability} size="medium" />
        </div>
      </div>
    </div>
  )
}

/** 有对话时放在输入框上面的一条：已经有的内容照常能看。 */
export function UnavailableNotice({ availability }: { availability: Unusable }) {
  const connecting = availability.state === 'disconnected' && availability.waiting
  return (
    <div role="status" className="flex items-start gap-2 border-t border-border px-4 py-2 text-callout text-muted-foreground">
      {connecting ? <Spinner className="relative top-px icon-14" /> : <CircleAlert className="relative top-px icon-14 text-warning" aria-hidden />}
      <div className="flex min-w-0 flex-wrap gap-x-2.5 gap-y-1">
        <span>{availability.reason}</span>
        <Remedies availability={availability} variant="link" size="inline" className="text-callout" />
      </div>
    </div>
  )
}

function Remedies({ availability, ...button }: { availability: Unusable } & Pick<ButtonProps, 'variant' | 'size' | 'className'>) {
  const run = useMutation({ mutationFn: (remedy: Remedy) => apply(remedy) })
  const remedies = availability.state === 'setup' ? (['settings'] as const) : availability.remedies
  return remedies.map((remedy) => (
    <Button key={remedy} {...button} disabled={run.isPending} onClick={() => run.mutate(remedy)}>
      {remedyName(remedy)}
    </Button>
  ))
}

function remedyName(remedy: Remedy): string {
  switch (remedy) {
    case 'retry':
      return t('重试')
    case 'relaunch':
      return t('重新启动 Amai')
    case 'downloads':
      return t('打开下载页面…')
    case 'devices':
      return t('打开设备设置…')
    case 'settings':
      return t('打开设置…')
  }
}

async function apply(remedy: Remedy): Promise<void> {
  switch (remedy) {
    case 'retry':
      await call(NodeService.method.retryHubConnection, {})
      return
    case 'relaunch':
      await call(NodeService.method.relaunch, {})
      return
    case 'downloads':
      await call(NodeService.method.openExternal, { target: { case: 'page', value: KnownPage.RELEASES } })
      return
    case 'devices':
      return openSettings(SettingsPage.DEVICES)
    case 'settings':
      return openSettings(SettingsPage.ASSISTANT)
  }
}
