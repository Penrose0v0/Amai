/** 设置的「隐私」：谁能读到什么、保留多久、备份与存储。规则由 Hub 执行，这里查看与修改。 */
import { useQuery } from '@tanstack/react-query'
import { FormPage } from '@/components/form'
import { RemoteHubNotice } from '@/components/remote-hub-notice'
import { ErrorState, LoadingState } from '@/components/states'
import { PrivacyService } from '@/gen/amai/v1/privacy_pb'
import type { GetSettingsResponse, HostSettings } from '@/gen/amai/v1/settings_pb'
import { useHubSettings } from '@/lib/hub-settings'
import { t } from '@/lib/i18n'
import { rpcQuery } from '@/lib/rpc'
import { AccessSections } from './privacy/access'
import { BackupSection } from './privacy/backup'
import { EngineSection } from './privacy/engine'
import { LevelsSection } from './privacy/levels'
import { RetentionSection } from './privacy/retention'
import { StorageSection } from './privacy/storage'

export default function PrivacyPage() {
  const hub = useHubSettings()
  return (
    <FormPage>
      <RemoteHubNotice />
      <LevelsSection />
      {hub.data?.settings ? (
        <HubSections hub={hub.data} settings={hub.data.settings} />
      ) : hub.error ? (
        <ErrorState title={t('无法读取设置')} error={hub.error} onRetry={() => void hub.refetch()} />
      ) : (
        <LoadingState />
      )}
    </FormPage>
  )
}

function HubSections({ hub, settings }: { hub: GetSettingsResponse; settings: HostSettings }) {
  // 新的记录不发变更通知：每次打开这一页都重新数一遍，之后由用户刷新。
  const statistics = useQuery({ ...rpcQuery(PrivacyService.method.getStatistics, {}), refetchOnMount: 'always' })
  return (
    <>
      <EngineSection hub={hub} settings={settings} />
      <AccessSections />
      <RetentionSection settings={settings} />
      {settings.backup ? <BackupSection backup={settings.backup} databaseBytes={statistics.data?.fileBytes} /> : null}
      <StorageSection statistics={statistics} />
    </>
  )
}
