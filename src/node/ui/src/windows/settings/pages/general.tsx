/** 设置的「通用」：开始与暂停记录、登录时打开、语言、记忆的 Markdown 导出。 */
import { Code, ConnectError } from '@connectrpc/connect'
import { useMutation } from '@tanstack/react-query'
import { FormContent, FormPage, FormRow, FormSection } from '@/components/form'
import { InlineError } from '@/components/states'
import { Button } from '@/components/ui/button'
import { Switch } from '@/components/ui/choice'
import { Select } from '@/components/ui/menu'
import { Folder, HubFailure, InterfaceLanguage, IssueKind, NodeService, OpenAtLogin, RecordingState, type Preferences } from '@/gen/amai/node/v1/node_pb'
import { errorText } from '@/lib/errors'
import { formatDateTime, toDate } from '@/lib/format'
import { useHubSettings, useUpdateHubSettings } from '@/lib/hub-settings'
import { t } from '@/lib/i18n'
import { useNodeStatus } from '@/lib/node-status'
import { useUpdatePreferences } from '@/lib/preferences'
import { rpcMutation } from '@/lib/rpc'
import { FolderRow } from '../shared/folder-row'
import { IssueList } from '../shared/issue-list'
import { useLivePreferences } from '../shared/live-preferences'
import { recordingStateName } from '../shared/recording'

export default function GeneralPage() {
  const { data, error, refetch } = useLivePreferences()
  const preferences = data?.preferences
  return (
    <FormPage>
      <RecordingSection />
      {!preferences && error ? <InlineError error={error} onRetry={() => void refetch()} /> : null}
      <OpenAtLoginSection preferences={preferences} onFailure={() => void refetch()} />
      <LanguageSection preferences={preferences} />
      <ExportSection preferences={preferences} />
    </FormPage>
  )
}

/** 说明"为什么现在没有在记录、怎样才能继续"的问题。其余的在「运行状态」里。 */
const RECORDING_ISSUES: readonly IssueKind[] = [IssueKind.CONFIG, IssueKind.SCREEN_RECORDING_PERMISSION]

function RecordingSection() {
  const status = useNodeStatus()
  const change = useMutation(rpcMutation(NodeService.method.setRecording))
  const state = status?.recording?.state ?? RecordingState.UNSPECIFIED
  const paused = state === RecordingState.PAUSED
  // v0.2 的数据还没有迁移时没有 Hub 可以保存，不能开始。
  const blocked = state === RecordingState.UNSPECIFIED || (paused && status?.hub?.failure === HubFailure.LEGACY_DATA)
  return (
    <FormSection title={t('记录')} footer={<p>{t('暂停期间不记录屏幕；已经记录的内容照常整理成记忆。')}</p>}>
      <FormRow label={t('状态')}>
        <span role="status">{recordingStateName(state)}</span>
        <Button disabled={blocked || change.isPending} onClick={() => change.mutate({ recording: paused })}>
          {paused ? t('继续') : t('暂停')}
        </Button>
      </FormRow>
      {change.isError ? <Failure text={errorText(change.error)} /> : null}
      {status ? <IssueList status={status} issues={status.issues.filter((issue) => RECORDING_ISSUES.includes(issue.kind))} /> : null}
    </FormSection>
  )
}

function OpenAtLoginSection({ preferences, onFailure }: { preferences: Preferences | undefined; onFailure: () => void }) {
  const update = useUpdatePreferences()
  const state = preferences?.openAtLogin ?? OpenAtLogin.UNSPECIFIED
  const registered = state === OpenAtLogin.ON || state === OpenAtLogin.REQUIRES_APPROVAL
  return (
    <FormSection title={t('启动')} footer={<p>{t('登录这台 Mac 之后在菜单栏里打开，并恢复上次的记录状态：之前在记录就继续记录，之前暂停着就保持暂停。')}</p>}>
      <FormRow label={t('登录时自动打开 Amai')}>
        {(control) => (
          <Switch
            {...control}
            checked={update.isPending ? update.variables.openAtLogin : registered}
            disabled={!preferences || state === OpenAtLogin.UNAVAILABLE || update.isPending}
            onCheckedChange={(openAtLogin) => update.mutate({ openAtLogin }, { onError: onFailure })}
          />
        )}
      </FormRow>
      {state === OpenAtLogin.REQUIRES_APPROVAL ? <Note text={t('macOS 还没有允许：请在系统设置的「登录项」里打开 Amai。')} /> : null}
      {state === OpenAtLogin.UNAVAILABLE ? <Note text={t('这份 Amai 不能登记为登录项：请先把它移到「应用程序」文件夹，再从那里打开。')} /> : null}
      {update.isError ? <Failure text={t('没有改成功：{0}', systemReason(update.error))} /> : null}
    </FormSection>
  )
}

/** 登录项由系统管理，系统给出的原因已经是用户的语言，直接显示。 */
function systemReason(error: unknown): string {
  const { code, rawMessage } = ConnectError.from(error)
  return code === Code.Internal && rawMessage !== '' ? rawMessage : errorText(error)
}

/** 语言的名称用它自己的写法，不翻译。 */
const LANGUAGE_NAMES = { 'zh-Hans': '简体中文', en: 'English', ja: '日本語' } as const

const MEMORY_LANGUAGES = Object.entries(LANGUAGE_NAMES).map(([value, label]) => ({ value, label }))

function LanguageSection({ preferences }: { preferences: Preferences | undefined }) {
  const hub = useNodeStatus()?.hub
  const updatePreferences = useUpdatePreferences()
  const hubSettings = useHubSettings()
  const updateSettings = useUpdateHubSettings()
  const saved = hubSettings.data?.settings?.memoryLanguage ?? ''
  const shown = updatePreferences.isPending ? updatePreferences.variables.interfaceLanguage : preferences?.interfaceLanguage
  return (
    <FormSection
      title={t('语言')}
      footer={
        <>
          <p>{t('记忆语言用于之后新写入或修改的活动记录与记忆，已保存的内容保持原样。')}</p>
          {hub?.remote ? <p>{t('记忆语言保存在「{0}」上，对连接它的所有设备生效。', hub.name)}</p> : null}
        </>
      }
    >
      <FormRow label={t('界面语言')}>
        {({ id }) => (
          <Select
            id={id}
            value={String(shown ?? '')}
            disabled={!preferences || updatePreferences.isPending}
            onValueChange={(value) => updatePreferences.mutate({ interfaceLanguage: Number(value) })}
            options={[
              { value: String(InterfaceLanguage.SYSTEM), label: t('跟随系统') },
              { value: String(InterfaceLanguage.ZH_HANS), label: LANGUAGE_NAMES['zh-Hans'] },
              { value: String(InterfaceLanguage.EN), label: LANGUAGE_NAMES.en },
              { value: String(InterfaceLanguage.JA), label: LANGUAGE_NAMES.ja },
            ]}
          />
        )}
      </FormRow>
      {updatePreferences.isError ? <Failure text={t('保存配置失败：{0}', errorText(updatePreferences.error))} /> : null}
      <FormRow label={t('记忆语言')}>
        {({ id }) => (
          <Select
            id={id}
            value={(updateSettings.isPending && updateSettings.variables.settings.memoryLanguage) || saved}
            disabled={!hubSettings.data || updateSettings.isPending}
            placeholder={hubSettings.isPending ? t('正在读取…') : '—'}
            onValueChange={(memoryLanguage) => updateSettings.mutate({ paths: ['memory_language'], settings: { memoryLanguage } })}
            options={MEMORY_LANGUAGES}
          />
        )}
      </FormRow>
      {updateSettings.isError ? <Failure text={t('保存配置失败：{0}', errorText(updateSettings.error))} /> : null}
      {hubSettings.isError && !hubSettings.data ? <Failure text={errorText(hubSettings.error)} onRetry={() => void hubSettings.refetch()} /> : null}
    </FormSection>
  )
}

function ExportSection({ preferences }: { preferences: Preferences | undefined }) {
  const hub = useNodeStatus()?.hub
  if (hub?.remote) {
    return (
      <FormSection title={t('Markdown 导出')} footer={<p>{t('记忆保存在「{0}」的数据库里，在主窗口查看、修改与删除。定时的 Markdown 导出也在那台 Mac 上。', hub.name)}</p>}>
        <FormRow label={t('位置')}>{t('在「{0}」上', hub.name)}</FormRow>
      </FormSection>
    )
  }
  const exported = toDate(preferences?.lastExportTime)
  return (
    <FormSection
      title={t('Markdown 导出')}
      footer={<p>{t('记忆保存在这台 Mac 的数据库里，在主窗口查看、修改与删除。这个文件夹是它的 Markdown 导出，每 10 分钟更新一次；直接改这里的文件不会改变记忆。')}</p>}
    >
      <FolderRow label={t('位置')} description={<span className="break-all select-text">{preferences?.memoryFolder}</span>} folder={Folder.MEMORY} />
      <FormRow label={t('上次导出')}>{exported ? formatDateTime(exported) : t('尚无')}</FormRow>
    </FormSection>
  )
}

function Note({ text }: { text: string }) {
  return <FormContent className="text-callout text-muted-foreground">{text}</FormContent>
}

function Failure({ text, onRetry }: { text: string; onRetry?: () => void }) {
  return (
    <FormContent>
      <InlineError error={text} onRetry={onRetry} />
    </FormContent>
  )
}
