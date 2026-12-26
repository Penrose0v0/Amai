/** 设置的「运行状态」：采集、与 Hub 的连接、感知数据与记忆生成此刻怎么样。只有数量与时刻，没有记录的内容。 */
import { useMutation, useQuery } from '@tanstack/react-query'
import type { ReactNode } from 'react'
import { FormContent, FormPage, FormRow, FormSection } from '@/components/form'
import { InlineError } from '@/components/states'
import { Button } from '@/components/ui/button'
import {
  HubPhase,
  NodeService,
  PermissionKind,
  PermissionState,
  PowerProfile,
  RecordingState,
  SettingsPage,
  type CaptureMetrics,
  type NodeStatus,
} from '@/gen/amai/node/v1/node_pb'
import { ModelAccountService, type ChatGPTAccount } from '@/gen/amai/v1/model_accounts_pb'
import { ModelSource } from '@/gen/amai/v1/settings_pb'
import { MemoryEngineReadiness, type MemoryGenerationStatus } from '@/gen/amai/v1/status_pb'
import { formatBytes, formatDateTime, formatDateTimeSeconds, formatNumber, formatTimeSeconds, toDate } from '@/lib/format'
import { useHubSettings } from '@/lib/hub-settings'
import { t } from '@/lib/i18n'
import { useNodeStatus } from '@/lib/node-status'
import { rpcMutation, rpcQuery } from '@/lib/rpc'
import { hubPhaseName } from '../shared/hub-connection'
import { IssueList } from '../shared/issue-list'
import { useLivePreferences } from '../shared/live-preferences'
import { captureMetrics, hubStatus, storeStatistics } from '../shared/live-status'
import { modelLabel } from '../shared/memory-model'
import { recordingStateName } from '../shared/recording'

export default function StatusPage() {
  const status = useNodeStatus()
  return (
    <FormPage>
      {status && status.issues.length > 0 ? (
        <FormSection title={t('需要注意')}>
          <IssueList status={status} page={SettingsPage.STATUS} />
        </FormSection>
      ) : null}
      <CaptureSection status={status} />
      {status ? <HubSection status={status} /> : null}
      <ObservationsSection />
      <GenerationSection />
      {/* 连着别的设备上的 Hub 时，导出在那台设备上。 */}
      {status?.hub?.remote ? null : <ExportSection />}
    </FormPage>
  )
}

function CaptureSection({ status }: { status: NodeStatus | undefined }) {
  const { data, error, refetch } = useQuery(captureMetrics())
  const metrics = data?.metrics
  return (
    <FormSection title={t('屏幕采集')}>
      {status && metrics ? (
        <CaptureRows status={status} metrics={metrics} />
      ) : (
        <FormContent>
          {error ? (
            <InlineError error={error} onRetry={() => void refetch()} />
          ) : (
            <p role="status" className="text-muted-foreground">
              {t('正在启动…')}
            </p>
          )}
        </FormContent>
      )}
    </FormSection>
  )
}

function CaptureRows({ status: { recording, permissions }, metrics }: { status: NodeStatus; metrics: CaptureMetrics }) {
  const lastCapture = toDate(metrics.lastCaptureTime)
  const permission = permissions.find(({ kind }) => kind === PermissionKind.SCREEN_RECORDING)
  const state = recording?.state ?? RecordingState.UNSPECIFIED
  return (
    <>
      <FormRow label={t('状态')}>{state === RecordingState.FAILING ? t('截图连续失败') : recordingStateName(state)}</FormRow>
      <FormRow label={t('已截图')}>{t('{0}（其中画面重复 {1}）', formatNumber(metrics.captured), formatNumber(metrics.duplicates))}</FormRow>
      {metrics.displays > 0 ? <FormRow label={t('显示器')}>{t('{0} 块', metrics.displays)}</FormRow> : null}
      <FormRow label={t('跳过')} description={t('暂停、密码输入、排除的应用等原因跳过的截图次数。')}>
        {formatNumber(metrics.skipped)}
      </FormRow>
      <FormRow label={t('失败')}>{formatNumber(metrics.failures)}</FormRow>
      {lastCapture ? <FormRow label={t('上次截图')}>{formatTimeSeconds(lastCapture)}</FormRow> : null}
      {metrics.lastError ? (
        <FormRow label={t('上次错误')}>
          <span className="break-all">{metrics.lastError}</span>
        </FormRow>
      ) : null}
      <FormRow label={t('应用切换')}>{formatNumber(metrics.focusChanges)}</FormRow>
      <FormRow label={t('原始数据缓冲')}>{formatBytes(metrics.spoolBytes)}</FormRow>
      {metrics.pendingRecognitions > 0 ? <FormRow label={t('等待识别文字')}>{t('{0} 条', formatNumber(metrics.pendingRecognitions))}</FormRow> : null}
      <FormRow label={t('电源档位')}>{pace(metrics)}</FormRow>
      {recording?.systemBlocked ? <FormRow label={t('系统')}>{t('睡眠或锁屏，暂不截图')}</FormRow> : null}
      {permission && permission.state !== PermissionState.NOT_REQUIRED ? (
        <FormRow label={t('屏幕录制权限')}>
          {permission.state !== PermissionState.GRANTED ? t('未授权') : permission.needsRelaunch ? t('已授权，重新启动后生效') : t('已授权')}
        </FormRow>
      ) : null}
    </>
  )
}

/** 档位与它决定的截图间隔。暂停时没有间隔。 */
function pace({ powerProfile, intervalSeconds }: CaptureMetrics): string {
  const profile = powerProfileName(powerProfile)
  return intervalSeconds > 0 ? t('{0} · 间隔 {1}', profile, t('{0} 秒', intervalSeconds)) : profile
}

function powerProfileName(profile: PowerProfile): string {
  switch (profile) {
    case PowerProfile.PERFORMANCE:
      return t('高性能')
    case PowerProfile.BALANCED:
      return t('平衡')
    case PowerProfile.SAVER:
      return t('省电')
    case PowerProfile.PAUSED:
      return t('暂停')
    default:
      return '—'
  }
}

/** 记录先进这台设备的缓冲，再交给 Hub 保存；连不上时缓冲会变长。 */
function HubSection({ status: { hub, outbox } }: { status: NodeStatus }) {
  const retry = useMutation(rpcMutation(NodeService.method.retryHubConnection))
  if (!hub) return null
  const pending = outbox?.pending ?? 0n
  const dropped = outbox?.dropped ?? 0n
  const oldest = pending > 0n ? toDate(outbox?.oldestPendingTime) : undefined
  const lastAccepted = toDate(outbox?.lastAcceptedTime)
  return (
    <FormSection title="Amai Hub">
      <FormRow label={t('连接')}>
        <span role="status">{hubPhaseName(hub)}</span>
        {hub.remote && hub.phase === HubPhase.UNREACHABLE ? (
          <Button disabled={retry.isPending} onClick={() => retry.mutate({})}>
            {t('重试')}
          </Button>
        ) : null}
      </FormRow>
      {retry.isError ? (
        <FormContent>
          <InlineError error={retry.error} />
        </FormContent>
      ) : null}
      <FormRow label={t('位置')}>
        <span className="break-all">{hub.remote ? `${hub.name} · ${hub.address}` : t('这台 Mac')}</span>
      </FormRow>
      {hub.hubVersion ? <FormRow label={t('版本')}>{hub.hubVersion}</FormRow> : null}
      <FormRow label={t('等待保存的记录')} description={oldest ? t('最早的一条：{0}', formatDateTime(oldest)) : undefined}>
        {pending > 0n ? `${t('{0} 条', formatNumber(pending))} · ${formatBytes(outbox?.pendingBytes ?? 0n)}` : t('没有')}
      </FormRow>
      {lastAccepted ? <FormRow label={t('上次保存')}>{formatDateTimeSeconds(lastAccepted)}</FormRow> : null}
      {dropped > 0n ? (
        <FormRow label={t('没有保存的记录')} description={t('超过了缓冲的容量或期限，已经删除，没有交给 Amai Hub。')}>
          {t('{0} 条', formatNumber(dropped))}
        </FormRow>
      ) : null}
    </FormSection>
  )
}

/** 主数据库里的感知数据。它不依赖记忆模型：模型没配或出错时这里照常增长。 */
function ObservationsSection() {
  const { data: statistics, error, refetch } = useQuery(storeStatistics())
  if (!statistics) return error ? <Unreadable title={t('感知数据')} error={error} onRetry={() => void refetch()} /> : null
  const latest = toDate(statistics.latest)
  return (
    <FormSection title={t('感知数据')}>
      <FormRow label={t('已保存')} description={t('每个窗口每次采集一条记录；画面不变时多条记录共用同一份文字。')}>
        {t('记录 {0} 条 · 文字 {1} 份', formatNumber(statistics.observations), formatNumber(statistics.contents))}
      </FormRow>
      {statistics.fileBytes === undefined ? null : <FormRow label={t('占用空间')}>{formatBytes(statistics.fileBytes)}</FormRow>}
      {latest ? <FormRow label={t('最新一条')}>{formatDateTimeSeconds(latest)}</FormRow> : null}
    </FormSection>
  )
}

function GenerationSection() {
  const settings = useHubSettings()
  const { data } = useQuery(hubStatus())
  const model = settings.data?.settings?.memoryModel
  const usesChatGPT = model?.source === ModelSource.CHATGPT_PLAN
  // Hub 不为账号发变更通知：每次打开这一页都重读。
  const account = useQuery({ ...rpcQuery(ModelAccountService.method.getChatGPTAccount, {}), enabled: usesChatGPT, refetchOnMount: 'always' }).data?.account
  if (!settings.data) return settings.error ? <Unreadable title={t('记忆生成')} error={settings.error} onRetry={() => void settings.refetch()} /> : null
  return (
    <FormSection title={t('记忆生成')}>
      <FormRow label={t('记忆模型')}>
        <span className="break-all">{model ? modelLabel(model) : t('未选择')}</span>
      </FormRow>
      {data?.memoryGeneration ? <GenerationRows generation={data.memoryGeneration} /> : null}
      {usesChatGPT && account ? <FormRow label="ChatGPT">{accountState(account)}</FormRow> : null}
    </FormSection>
  )
}

function GenerationRows({ generation }: { generation: MemoryGenerationStatus }) {
  const processedUntil = toDate(generation.processedUntil)
  const lastRun = toDate(generation.lastRunTime)
  return (
    <>
      <FormRow label={t('状态')}>{generationState(generation)}</FormRow>
      {processedUntil ? <FormRow label={t('已整理到')}>{formatDateTime(processedUntil)}</FormRow> : null}
      {lastRun ? <FormRow label={t('最近一次运行')}>{formatDateTimeSeconds(lastRun)}</FormRow> : null}
      <FormRow label={t('本次启动累计')} description={t('没有可用的模型时，只按屏幕记录写不经模型的占位时间线。')}>
        {t('模型运行 {0} 次 · 占位时间线 {1} 次', formatNumber(generation.agentRuns), formatNumber(generation.fallbackRuns))}
      </FormRow>
      {generation.consecutiveFailures > 0 ? (
        <FormRow label={t('连续失败')}>
          <span className="text-warning">{formatNumber(generation.consecutiveFailures)}</span>
        </FormRow>
      ) : null}
    </>
  )
}

function generationState({ enabled, engineReadiness }: MemoryGenerationStatus): string {
  if (!enabled) return t('未开启')
  switch (engineReadiness) {
    case MemoryEngineReadiness.READY:
      return t('运行中')
    case MemoryEngineReadiness.NOT_CONFIGURED:
      return t('还没有选择记忆模型')
    case MemoryEngineReadiness.CLOUD_NOT_CONFIRMED:
      return t('等待确认发送范围')
    default:
      return t('记忆模型不可用')
  }
}

function accountState({ signedIn, email, planUsageGranted }: ChatGPTAccount): string {
  if (!signedIn) return t('未登录')
  return `${t('已登录 {0}', email)}${planUsageGranted ? ' · Using ChatGPT plan' : t(' · 未授予套餐用量')}`
}

function ExportSection() {
  const exported = toDate(useLivePreferences().data?.preferences?.lastExportTime)
  return (
    <FormSection title={t('Markdown 导出')}>
      <FormRow label={t('文件上次修改')} description={t('记忆保存在主数据库里，每 10 分钟导出一次到记忆文件夹；没有变化的文件不重写。')}>
        {exported ? formatDateTimeSeconds(exported) : t('尚无')}
      </FormRow>
    </FormSection>
  )
}

function Unreadable({ title, error, onRetry }: { title: ReactNode; error: unknown; onRetry: () => void }) {
  return (
    <FormSection title={title}>
      <FormContent>
        <InlineError error={error} onRetry={onRetry} />
      </FormContent>
    </FormSection>
  )
}
