import { useState } from 'react'
import { FormRow, FormSection } from '@/components/form'
import { Button } from '@/components/ui/button'
import type { HubConnection } from '@/gen/amai/node/v1/node_pb'
import { t } from '@/lib/i18n'
import { usePreferences } from '@/lib/preferences'
import { JoinHubDialog } from '@/components/join/join-dialog'
import { InterfaceLanguageRow, MemoryLanguageRow } from '@/windows/settings/shared/language-rows'
import { StepPage } from '../step-page'

/** 语言，以及是不是接着用另一台设备上已有的记忆。 */
export function WelcomeStep({ hub }: { hub: HubConnection | undefined }) {
  const preferences = usePreferences()
  const [joining, setJoining] = useState(false)
  const remote = hub?.remote ?? false
  return (
    <StepPage title={t('欢迎使用 Amai')} subtitle={t('Amai 在后台记下你在电脑上做的事，整理成可以随时查看的活动记录和长期记忆。')}>
      <FormSection footer={remote ? null : <p>{t('记忆语言是 Amai 写入记忆时使用的语言，之后可以在设置中修改。')}</p>}>
        <InterfaceLanguageRow preferences={preferences} />
        {remote ? null : <MemoryLanguageRow />}
      </FormSection>
      <FormSection
        footer={
          <p>{remote ? t('这台 Mac 的屏幕记录会存到那台 Mac，记忆也在那里。') : t('连接之后，两台 Mac 共用同一份记忆。也可以之后在设置的「设备」里连接。')}</p>
        }
      >
        {remote ? (
          <FormRow label={t('已连接到')}>{hub?.name}</FormRow>
        ) : (
          <FormRow label={t('已经在另一台 Mac 上使用 Amai？')}>
            <Button onClick={() => setJoining(true)}>{t('连接…')}</Button>
          </FormRow>
        )}
      </FormSection>
      <JoinHubDialog open={joining} onOpenChange={setJoining} />
    </StepPage>
  )
}
