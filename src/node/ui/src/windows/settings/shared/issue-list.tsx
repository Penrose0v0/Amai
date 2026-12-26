/** 需要用户知道的问题，每条带上能做的操作。放在 `FormSection` 里，一条占一行。 */
import { useMutation } from '@tanstack/react-query'
import { TriangleAlert } from 'lucide-react'
import { FormContent } from '@/components/form'
import { InlineError } from '@/components/states'
import { Button } from '@/components/ui/button'
import { Progress } from '@/components/ui/feedback'
import { Folder, HubPhase, IssueAction, IssueKind, KnownPage, NodeService, PermissionKind, SettingsPage, type Issue, type NodeStatus } from '@/gen/amai/node/v1/node_pb'
import { call } from '@/lib/rpc'
import { openSettings } from '@/lib/settings-window'
import { issueActionName, issueText } from './issue-text'
import { useShowSettingsPage } from './navigation'

interface IssueListProps {
  status: NodeStatus
  issues?: readonly Issue[]
  /** 用户已经在这一页上，不必再给"打开这一页"。 */
  page?: SettingsPage
}

export function IssueList({ status, issues = status.issues, page }: IssueListProps) {
  return issues.map((issue, index) => <IssueRow key={`${issue.kind}-${index}`} issue={issue} status={status} page={page} />)
}

/** 打开设置某一页的操作。 */
const PAGES: Partial<Record<IssueAction, SettingsPage>> = {
  [IssueAction.OPEN_STATUS]: SettingsPage.STATUS,
  [IssueAction.OPEN_MODEL_SETTINGS]: SettingsPage.MODEL,
  [IssueAction.OPEN_DEVICES]: SettingsPage.DEVICES,
  [IssueAction.OPEN_ASSISTANT_SETTINGS]: SettingsPage.ASSISTANT,
}

function IssueRow({ issue, status, page: current }: { issue: Issue; status: NodeStatus; page: SettingsPage | undefined }) {
  const show = useShowSettingsPage()
  const run = useMutation({ mutationFn: performIssueAction })
  const { message, notes } = issueText(issue, status)
  const upgrading = issue.kind === IssueKind.HUB_PROCESS && status.hub?.phase === HubPhase.UPGRADING_DATABASE
  const actions = issue.actions.flatMap((action) => {
    const name = issueActionName(action)
    const page = PAGES[action]
    if (!name || (page !== undefined && page === current)) return []
    return [{ action, name, run: () => (page === undefined ? run.mutate(action) : show(page)) }]
  })
  return (
    <FormContent className="flex items-start gap-2">
      <TriangleAlert className="relative top-[2px] icon-14 text-warning" aria-hidden />
      <div className="flex min-w-0 flex-1 flex-col gap-1">
        <p className="text-warning select-text">{message}</p>
        {notes.map((note) => (
          <p key={note} className="text-callout text-muted-foreground">
            {note}
          </p>
        ))}
        {upgrading ? <Progress className="mt-1" value={status.hub?.progressPercent ?? 0} aria-label={message} /> : null}
        {actions.length > 0 ? (
          <div className="mt-1 flex flex-wrap gap-2">
            {actions.map(({ action, name, run: start }) => (
              <Button key={action} disabled={run.isPending} onClick={start}>
                {name}
              </Button>
            ))}
          </div>
        ) : null}
        {run.isError ? <InlineError error={run.error} /> : null}
      </div>
    </FormContent>
  )
}

/** 设置窗口里换页不经过这里：就在同一个窗口里换。 */
export function performIssueAction(action: IssueAction): Promise<unknown> {
  const page = PAGES[action]
  if (page !== undefined) return openSettings(page)
  switch (action) {
    case IssueAction.GRANT_SCREEN_RECORDING:
      return call(NodeService.method.requestPermission, { kind: PermissionKind.SCREEN_RECORDING })
    case IssueAction.RELAUNCH:
      return call(NodeService.method.relaunch, {})
    case IssueAction.REVEAL_CONFIG:
      return call(NodeService.method.revealFolder, { folder: Folder.CONFIG })
    case IssueAction.OPEN_DOWNLOADS:
      return call(NodeService.method.openExternal, { target: { case: 'page', value: KnownPage.RELEASES } })
    default:
      return Promise.resolve()
  }
}
