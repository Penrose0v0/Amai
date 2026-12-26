import { useMutation, useQuery } from '@tanstack/react-query'
import { useState } from 'react'
import { FormContent, FormRow, FormSection } from '@/components/form'
import { InlineError } from '@/components/states'
import { Button } from '@/components/ui/button'
import { ConfirmDialog } from '@/components/ui/dialog'
import { PairingService, type Device } from '@/gen/amai/v1/pairing_pb'
import { formatRelative, toDate } from '@/lib/format'
import { t } from '@/lib/i18n'
import { rpcMutation, rpcQuery } from '@/lib/rpc'
import { LIVE_INTERVAL } from './live'

/** 能用这个 Hub 的设备。Hub 本机的管理身份与已经移除的不列出。 */
export function PairedDevicesSection() {
  const { data, dataUpdatedAt, error, refetch } = useQuery({ ...rpcQuery(PairingService.method.listDevices, {}), staleTime: 0, refetchInterval: LIVE_INTERVAL })
  const [removing, setRemoving] = useState<Device>()
  const devices = (data?.devices ?? []).filter((device) => !device.isHub && !device.revokedAt).sort(byCallerThenPairing)
  if (devices.length === 0 && !error) return null
  return (
    <FormSection title={t('已配对的设备')}>
      {devices.map((device) => (
        <FormRow key={device.id} label={<span className="break-words">{device.name}</span>} description={device.isCaller ? undefined : lastSeen(device, dataUpdatedAt)}>
          {device.isCaller ? (
            t('这台 Mac')
          ) : (
            <Button variant="destructive" onClick={() => setRemoving(device)}>
              {t('移除…')}
            </Button>
          )}
        </FormRow>
      ))}
      {error ? (
        <FormContent>
          <InlineError error={error} onRetry={() => void refetch()} />
        </FormContent>
      ) : null}
      {removing ? <RemoveDeviceDialog device={removing} onClose={() => setRemoving(undefined)} /> : null}
    </FormSection>
  )
}

function byCallerThenPairing(a: Device, b: Device): number {
  return Number(b.isCaller) - Number(a.isCaller) || (toDate(a.pairedAt)?.getTime() ?? 0) - (toDate(b.pairedAt)?.getTime() ?? 0)
}

/** 以读到列表的时刻为准。Hub 在别的设备上时两边的时钟可能差几秒，不写成"几秒后"。 */
function lastSeen({ lastSeenAt }: Device, readAt: number): string | undefined {
  const seen = toDate(lastSeenAt)
  return seen && t('上次连接：{0}', formatRelative(new Date(Math.min(seen.getTime(), readAt)), new Date(readAt)))
}

function RemoveDeviceDialog({ device, onClose }: { device: Device; onClose: () => void }) {
  const revoke = useMutation({ ...rpcMutation(PairingService.method.revokeDevice), onSuccess: onClose })
  return (
    <ConfirmDialog
      open
      onOpenChange={onClose}
      title={t('移除「{0}」？', device.name)}
      description={t('那台设备马上不能再上传和查看记忆，要重新配对才能恢复。它已经上传的内容保留。上面的外部 Agent 单独授权，要在「隐私」里另外撤销。')}
      confirmLabel={t('移除')}
      destructive
      pending={revoke.isPending}
      error={revoke.isError ? t('没有移除「{0}」，请稍后再试。', device.name) : undefined}
      onConfirm={() => revoke.mutate({ deviceId: device.id })}
    />
  )
}
