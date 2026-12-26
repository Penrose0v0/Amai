import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query'
import { useState } from 'react'
import { FormContent, FormRow, FormSection } from '@/components/form'
import { InlineError } from '@/components/states'
import { Switch } from '@/components/ui/choice'
import { Select } from '@/components/ui/menu'
import { DeviceService, NetworkAccessError, type NetworkAccess } from '@/gen/amai/node/v1/devices_pb'
import { t } from '@/lib/i18n'
import { call, invalidate, rpcQuery } from '@/lib/rpc'
import { LIVE_INTERVAL } from './live'

/** 下拉选择的取值不能是空字符串，"所有网络"用它代替。 */
const ALL = 'all'

/** 这台设备就是 Hub 时，其他设备能不能连接。 */
export function NetworkAccessSection() {
  const client = useQueryClient()
  // 地址用不了时 Node 会一直重试，这台设备的地址也会随网络变化：开着的时候跟着看。
  const { data, error, refetch } = useQuery({ ...rpcQuery(DeviceService.method.getNetworkAccess, {}), staleTime: 0, refetchInterval: LIVE_INTERVAL })
  const save = useMutation({
    mutationFn: (change: { enabled?: boolean; host?: string }) => call(DeviceService.method.setNetworkAccess, change),
    onSettled: () => invalidate(client, DeviceService.method.getNetworkAccess),
  })
  const access = data?.access
  if (!access) {
    return error ? (
      <FormSection title={t('这台 Mac')}>
        <FormContent>
          <InlineError error={error} onRetry={() => void refetch()} />
        </FormContent>
      </FormSection>
    ) : null
  }
  // Hub 不是由这台设备启动的：开不开由启动它的人决定。
  if (!access.managesHub) return null

  // Hub 照做要一点时间，期间先显示用户选的。
  const { enabled, host } = { ...access, ...(save.isPending ? save.variables : {}) }
  return (
    <FormSection
      title={t('这台 Mac')}
      footer={t('打开后，你的其他 Mac 可以把屏幕记录存到这台 Mac，并查看这里的记忆。每台新设备都要在这里确认一次；连接经过加密。Amai 退出或这台 Mac 睡眠时，其他设备先把记录存在自己那里，之后自动补传。')}
    >
      <FormRow label={t('允许其他设备连接')}>{(control) => <Switch {...control} checked={enabled} onCheckedChange={(next) => save.mutate({ enabled: next })} />}</FormRow>
      {enabled ? <NetworkRow access={access} host={host} onChange={(next) => save.mutate({ host: next })} /> : null}
      {enabled ? <Reachability access={access} /> : null}
      {save.isError ? (
        <FormContent>
          <InlineError error={save.error} />
        </FormContent>
      ) : null}
    </FormSection>
  )
}

function NetworkRow({ access, host, onChange }: { access: NetworkAccess; host: string; onChange: (host: string) => void }) {
  // 选定一个网络之后 Node 只给出它的地址。记下选之前看到的，可以直接换成另一个。
  const [seen, setSeen] = useState<readonly string[]>([])
  const available = access.host === '' ? access.reachableAddresses.flatMap(ipAddress) : seen
  const hosts = [...new Set([...available, ...(host === '' ? [] : [host])])]
  const choose = (value: string) => {
    setSeen(hosts)
    onChange(value === ALL ? '' : value)
  }
  return (
    <FormRow label={t('网络')}>
      {(control) => (
        <Select
          {...control}
          value={host || ALL}
          onValueChange={choose}
          options={[{ value: ALL, label: t('所有网络') }, ...hosts.map((address) => ({ value: address, label: address }))]}
        />
      )}
    </FormRow>
  )
}

/** 从 `192.0.2.7:7419`、`[fd00::7]:7419`、`fd00::7` 里取出 IP 地址。主机名不属于哪一个网络，不能选。 */
function ipAddress(address: string): string[] {
  const host = address.replace(/^\[(.+)\](:\d+)?$/, '$1').replace(/^([^:]+):\d+$/, '$1')
  return host.includes(':') || /^\d+(\.\d+){3}$/.test(host) ? [host] : []
}

/** 新设备上该输入什么；现在连不进来时为什么。还没有结果时什么都不说。 */
function Reachability({ access: { error, listening, reachableAddresses } }: { access: NetworkAccess }) {
  if (error !== NetworkAccessError.UNSPECIFIED) {
    return (
      <FormContent>
        <InlineError
          error={error === NetworkAccessError.ADDRESS_UNAVAILABLE ? t('这个地址现在用不了（网络没有连上，或端口被其他程序占用）。Amai 会自动重试。') : t('连不上 Amai Hub。')}
        />
      </FormContent>
    )
  }
  if (listening === '') return null
  return (
    <FormRow label={t('在新设备上输入')}>
      <ul className="flex max-w-[340px] flex-col gap-0.5 font-mono break-all">
        {reachableAddresses.map((address) => (
          <li key={address}>{address}</li>
        ))}
      </ul>
    </FormRow>
  )
}
