import { useState } from 'react'
import { FormRow, FormSection } from '@/components/form'
import { Button } from '@/components/ui/button'
import { DeviceService, JoinError, JoinStep, type JoinState } from '@/gen/amai/node/v1/devices_pb'
import { t } from '@/lib/i18n'
import { useWatch } from '@/lib/streams'
import { JoinHubDialog } from '@/windows/join/join-dialog'
import { SwitchHubDialog } from './switch-hub-dialog'

/** 用着自己的 Hub 时：改用另一台设备上的。配对过的可以直接接回去。 */
export function OtherHubSection() {
  const [join, setJoin] = useState<JoinState>()
  useWatch(DeviceService.method.watchJoin, {}, ({ state }) => setJoin(state))
  const [dialog, setDialog] = useState<'join' | 'reconnect'>()
  const close = () => setDialog(undefined)
  // 配对的过程中、失败之后，状态里的是用户输入的地址，不是这个 Hub 的。
  const isIdle = join?.step === JoinStep.UNSPECIFIED && join.error === JoinError.UNSPECIFIED
  return (
    <>
      <FormSection footer={t('连接之后，这台 Mac 的屏幕记录存到那台 Mac，看到的也是那台 Mac 上的记忆。这台 Mac 上现有的记忆留在原处，不会合并过去。')}>
        {join?.knownHubName ? (
          <FormRow label={<span className="break-words">{join.knownHubName}</span>} description={isIdle ? <span className="break-all">{join.address}</span> : undefined}>
            <Button onClick={() => setDialog('reconnect')}>{t('重新连接…')}</Button>
          </FormRow>
        ) : null}
        <FormRow label={t('使用另一台 Mac 上的记忆')}>
          <Button onClick={() => setDialog('join')}>{t('连接…')}</Button>
        </FormRow>
      </FormSection>
      <JoinHubDialog open={dialog === 'join'} onOpenChange={close} />
      <SwitchHubDialog open={dialog === 'reconnect'} onOpenChange={close} toHub={join?.knownHubName} />
    </>
  )
}
