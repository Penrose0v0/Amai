/** 设置的「设备」：这台设备用的是哪一个 Hub、接不接受其他设备、已配对的设备，以及换 Hub 时留下的记录（ADR-0026、ADR-0027）。 */
import { FormPage } from '@/components/form'
import { LoadingState } from '@/components/states'
import { useNodeStatus } from '@/lib/node-status'
import { outdatedSideText } from '../shared/issue-text'
import { NetworkAccessSection } from './devices/network-access'
import { OtherHubSection } from './devices/other-hub'
import { PairedDevicesSection } from './devices/paired-devices'
import { RemoteHubSection } from './devices/remote-hub'
import { SetAsideSection } from './devices/set-aside'

export default function DevicesPage() {
  const status = useNodeStatus()
  if (!status?.hub) return <LoadingState />
  const { hub } = status
  return (
    <FormPage>
      {hub.remote ? (
        <RemoteHubSection hub={hub} outdated={outdatedSideText(status)} />
      ) : (
        <>
          <NetworkAccessSection />
          <OtherHubSection />
        </>
      )}
      <PairedDevicesSection />
      <SetAsideSection />
    </FormPage>
  )
}
