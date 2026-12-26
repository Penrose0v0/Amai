/**
 * 等下去也读不出来的几种情况：这台设备上的 Hub 起不来，或者正在做要几分钟的准备；另一台设备上的 Hub 不再接受这台设备，或者
 * 两边的版本对不上。各页只知道"现在读不出来"，说不出原因。这时整个窗口只说明是怎么回事、能做什么。
 *
 * 中途断开、正在重新启动不算，几秒钟就好；连不上另一台设备也不算，它开着机就会自己连上。已经读到的内容还能看。
 */
import { useMutation } from '@tanstack/react-query'
import { RefreshCw, TriangleAlert } from 'lucide-react'
import { EmptyState, InlineError } from '@/components/states'
import { Button } from '@/components/ui/button'
import { Progress } from '@/components/ui/feedback'
import { HubFailure, HubPhase, IssueKind, type HubConnection, type Issue, type NodeStatus } from '@/gen/amai/node/v1/node_pb'
import { t } from '@/lib/i18n'
import { platform } from '@/lib/platform'
import { hubPhaseName } from '@/windows/settings/shared/hub-connection'
import { performIssueAction } from '@/windows/settings/shared/issue-list'
import { issueActionName, issueText } from '@/windows/settings/shared/issue-text'

const PREPARING: readonly HubPhase[] = [HubPhase.ADOPTING, HubPhase.UPGRADING_DATABASE]
const LASTING: readonly HubPhase[] = [...PREPARING, HubPhase.FAILED, HubPhase.INCOMPATIBLE]
const LASTING_ELSEWHERE: readonly HubPhase[] = [HubPhase.NEEDS_PAIRING, HubPhase.IDENTITY_CHANGED, HubPhase.INCOMPATIBLE]

export function standstill({ issues, hub }: NodeStatus): Issue | undefined {
  return issues.find(({ kind }) => {
    switch (kind) {
      case IssueKind.STARTUP:
        return hub?.phase !== HubPhase.CONNECTED
      case IssueKind.HUB_PROCESS:
        return hub !== undefined && LASTING.includes(hub.phase)
      case IssueKind.HUB_CONNECTION:
        return hub !== undefined && LASTING_ELSEWHERE.includes(hub.phase)
      default:
        return false
    }
  })
}

export function HubStandstill({ issue, status }: { issue: Issue; status: NodeStatus }) {
  const run = useMutation({ mutationFn: performIssueAction })
  const { hub } = status
  const isPreparing = issue.kind === IssueKind.HUB_PROCESS && hub !== undefined && PREPARING.includes(hub.phase)
  const { message, notes } = issueText(issue, status)
  // 顶栏也被盖住了：macOS 上要能照样拖动窗口。
  const drag = platform() === 'macos' ? { 'data-tauri-drag-region': true } : {}
  return (
    <div role={isPreparing ? undefined : 'alert'} className="fixed inset-0 z-30 flex items-center bg-background" {...drag}>
      <EmptyState icon={isPreparing ? RefreshCw : TriangleAlert} title={title(issue, hub)} description={[message, ...notes].join('\n')}>
        {hub?.phase === HubPhase.UPGRADING_DATABASE ? <Progress className="w-60" value={hub.progressPercent} aria-label={hubPhaseName(hub)} /> : null}
        {issue.actions.map((action) => (
          <Button key={action} disabled={run.isPending} onClick={() => run.mutate(action)}>
            {issueActionName(action)}
          </Button>
        ))}
        {run.isError ? <InlineError error={run.error} /> : null}
      </EmptyState>
    </div>
  )
}

function title({ kind }: Issue, hub: HubConnection | undefined): string {
  if (kind === IssueKind.STARTUP) return t('Amai 无法启动')
  if (hub?.failure === HubFailure.LEGACY_DATA) return t('需要先迁移以前的记忆')
  return hub && (kind === IssueKind.HUB_CONNECTION || PREPARING.includes(hub.phase)) ? hubPhaseName(hub) : t('Amai Hub 没有运行')
}
