/** 设置的「感知」：屏幕采集的参数、系统权限与不记录的内容。参数与排除名单写在配置文件里，这里只供查看。 */
import { useMutation, useQuery } from '@tanstack/react-query'
import { FormContent, FormPage, FormRow, FormSection } from '@/components/form'
import { InlineError } from '@/components/states'
import { Button } from '@/components/ui/button'
import {
  Folder,
  NodeService,
  PermissionKind,
  PermissionState,
  type ExcludedWindows,
  type GetPerceptionSettingsResponse,
  type Permission,
} from '@/gen/amai/node/v1/node_pb'
import { formatBytes } from '@/lib/format'
import { t } from '@/lib/i18n'
import { useNodeStatus } from '@/lib/node-status'
import { rpcMutation, rpcQuery } from '@/lib/rpc'
import { IssueList } from '../shared/issue-list'
import { losesExclusions } from '../shared/issue-text'
import { captureMetrics } from '../shared/live-status'

export default function PerceptionPage() {
  const settings = useQuery(rpcQuery(NodeService.method.getPerceptionSettings, {}))
  return (
    <FormPage>
      {settings.isError ? <InlineError error={settings.error} onRetry={() => void settings.refetch()} /> : null}
      <CaptureSection settings={settings.data} />
      <PermissionsSection />
      <ExclusionsSection settings={settings.data} />
    </FormPage>
  )
}

function CaptureSection({ settings }: { settings: GetPerceptionSettingsResponse | undefined }) {
  // 接上或拔掉显示器之后跟着变，不用很快。
  const displays = useQuery({ ...captureMetrics(), refetchInterval: 10_000 }).data?.metrics?.displays ?? 0
  return (
    <FormSection title={t('屏幕采集')}>
      <FormRow label={t('采集间隔')} description={t('电池供电或低电量时会自动拉长间隔。')}>
        {settings ? (settings.intervalSeconds === 1 ? t('每秒') : t('每 {0} 秒', settings.intervalSeconds)) : null}
      </FormRow>
      <FormRow label={t('显示器')}>{displays > 0 ? t('全部 {0} 块', displays) : t('全部')}</FormRow>
      <FormRow
        label={t('原始缓冲')}
        description={t(
          '未脱敏的原始画面只在这个临时缓冲里短暂保留，用来在省电或忙碌时事后补做文字识别；超过时间或容量上限自动删除。屏幕记录、活动记录与记忆不受影响，它们的保留期限在「隐私」里设置。',
        )}
      >
        {settings ? bufferLimits(settings) : null}
      </FormRow>
    </FormSection>
  )
}

function bufferLimits({ spoolMaxAgeSeconds, spoolMaxBytes }: GetPerceptionSettingsResponse): string {
  const bytes = formatBytes(spoolMaxBytes)
  return spoolMaxAgeSeconds < 7200 ? t('最多 {0} 分钟 · {1}', Math.floor(spoolMaxAgeSeconds / 60), bytes) : t('最多 {0} 小时 · {1}', Math.floor(spoolMaxAgeSeconds / 3600), bytes)
}

/** Windows 不需要这两项权限，整段不显示。 */
function PermissionsSection() {
  const permissions = useNodeStatus()?.permissions.filter(({ state }) => state !== PermissionState.NOT_REQUIRED) ?? []
  if (permissions.length === 0) return null
  return (
    <FormSection title={t('权限')}>
      {permissions.map((permission) => (
        <PermissionRow key={permission.kind} permission={permission} />
      ))}
    </FormSection>
  )
}

function PermissionRow({ permission: { kind, state, needsRelaunch } }: { permission: Permission }) {
  const request = useMutation(rpcMutation(NodeService.method.requestPermission))
  const open = useMutation(rpcMutation(NodeService.method.openPermissionSettings))
  const relaunch = useMutation(rpcMutation(NodeService.method.relaunch))
  const optional = kind === PermissionKind.ACCESSIBILITY
  const granted = state === PermissionState.GRANTED
  const error = request.error ?? open.error ?? relaunch.error
  return (
    <div>
      <FormRow label={optional ? t('辅助功能') : t('屏幕录制')}>
        <span role="status" className={granted || optional ? undefined : 'text-warning'}>
          {granted ? (needsRelaunch ? t('已授权，重新启动后生效') : t('已授权')) : optional ? t('未授权（可选）') : t('未授权')}
        </span>
        {granted && needsRelaunch ? (
          <Button disabled={relaunch.isPending} onClick={() => relaunch.mutate({})}>
            {t('重新启动')}
          </Button>
        ) : null}
        {granted ? null : (
          <Button disabled={request.isPending} onClick={() => request.mutate({ kind })}>
            {t('申请权限')}
          </Button>
        )}
        <Button disabled={open.isPending} onClick={() => open.mutate({ kind })}>
          {t('系统设置…')}
        </Button>
      </FormRow>
      {/* 右边有状态和两个按钮，说明放在它们下面，占满一行才读得顺。 */}
      {optional ? (
        <p className="-mt-1 px-3 pb-2 text-callout text-muted-foreground">
          {t('有了它，Amai 可以直接读取窗口里的文字，记录更完整；助手也用它读取你选中的文字。没有它，只靠识别屏幕画面上的文字。')}
        </p>
      ) : null}
      {error ? (
        <FormContent>
          <InlineError error={error} />
        </FormContent>
      ) : null}
    </div>
  )
}

function ExclusionsSection({ settings }: { settings: GetPerceptionSettingsResponse | undefined }) {
  const status = useNodeStatus()
  const reveal = useMutation(rpcMutation(NodeService.method.revealFolder))
  return (
    <FormSection
      title={t('不记录的内容')}
      footer={
        <>
          <p className="flex items-baseline justify-between gap-3">
            {t('排除的应用在配置文件中编辑，重新启动后生效。')}
            <Button variant="link" size="inline" className="text-callout" disabled={reveal.isPending} onClick={() => reveal.mutate({ folder: Folder.CONFIG })}>
              {t('显示配置文件')}
            </Button>
          </p>
          {reveal.isError ? <InlineError error={reveal.error} /> : null}
        </>
      }
    >
      {status ? <IssueList status={status} issues={status.issues.filter(losesExclusions)} /> : null}
      <FormRow label={t('密码输入')} description={t('检测到安全输入（例如密码框）时不记录。')}>
        {t('自动跳过')}
      </FormRow>
      <FormRow label={t('无痕窗口')} description={t('按浏览器给窗口的名称识别无痕窗口，可能认不出来：不想被记录时，请先暂停记录。可以在配置文件里关闭这一项。')}>
        {settings ? (settings.excludesPrivateWindows ? t('不记录') : t('会记录')) : null}
      </FormRow>
      {settings?.excludedApps.map((name) => (
        <FormRow key={name} label={name}>
          {t('不记录')}
        </FormRow>
      ))}
      {settings?.excludedWindows.map((rule) => (
        <FormRow key={`${rule.app}\n${rule.titleContains}`} label={windowRule(rule)}>
          {t('不记录')}
        </FormRow>
      ))}
    </FormSection>
  )
}

/** 一条窗口规则说的是哪些窗口。 */
function windowRule({ app, titleContains }: ExcludedWindows): string {
  if (titleContains === '') return app || t('全部窗口')
  return app ? t('{0}：标题里有「{1}」的窗口', app, titleContains) : t('标题里有「{0}」的窗口', titleContains)
}
