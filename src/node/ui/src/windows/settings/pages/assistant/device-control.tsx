/** 设备操控（ADR-0031）：这台设备允不允许被操作，以及 Agent 在每台设备上能做什么。与个人记忆的授权互不影响。 */
import { Code, ConnectError } from '@connectrpc/connect'
import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query'
import { FormContent, FormRow, FormSection } from '@/components/form'
import { InlineError } from '@/components/states'
import { Switch } from '@/components/ui/choice'
import { Select } from '@/components/ui/menu'
import { DeviceControlState, NodeService, type DeviceControl } from '@/gen/amai/node/v1/node_pb'
import { DeviceCapability, DeviceControlService, DeviceGrantMode, type GetDeviceControlResponse } from '@/gen/amai/v1/device_control_pb'
import { PairingService, type Device } from '@/gen/amai/v1/pairing_pb'
import { AGENT_PRINCIPAL } from '@/lib/agent'
import { t } from '@/lib/i18n'
import { useNodeStatus } from '@/lib/node-status'
import { call, invalidate, rpcMutation, rpcQuery } from '@/lib/rpc'

/** 设备随时连上、断开，不在变更订阅里：页面开着时每 3 秒读一次。读不到时留着上一次的。 */
const live = { staleTime: 0, refetchInterval: 3_000 }

const CAPABILITIES = [DeviceCapability.VIEW, DeviceCapability.OPEN, DeviceCapability.COMMAND, DeviceCapability.INPUT] as const

export function DeviceControlSections() {
  const { data: control } = useQuery({
    ...rpcQuery(DeviceControlService.method.getDeviceControl, {}),
    ...live,
    // 旧版本的 Hub 还没有设备操控：没有可以显示的，也不用一直问。
    refetchInterval: ({ state }) => (state.error && ConnectError.from(state.error).code === Code.Unimplemented ? false : live.refetchInterval),
  })
  const { data: paired } = useQuery({ ...rpcQuery(PairingService.method.listDevices, {}), ...live, enabled: control !== undefined })
  const devices = control ? (paired?.devices ?? []).filter((device) => !device.revokedAt && (attachment(control, device) || grantsOn(control, device).length > 0)) : []
  return (
    <>
      <ThisDeviceSection />
      {control && devices.map((device) => <DeviceSection key={device.id} device={device} control={control} />)}
    </>
  )
}

const attachment = ({ attached }: GetDeviceControlResponse, { id }: Device) => attached.find(({ deviceId }) => deviceId === id)
const grantsOn = ({ grants }: GetDeviceControlResponse, { id }: Device) => grants.filter((grant) => grant.principal === AGENT_PRINCIPAL && grant.deviceId === id)

function ThisDeviceSection() {
  const control = useNodeStatus()?.deviceControl
  const set = useMutation(rpcMutation(NodeService.method.setDeviceControl))
  const allowed = set.isPending ? set.variables.allowed === true : control?.allowed === true
  return (
    <FormSection
      title={t('设备操控')}
      footer={t(
        'Agent 经 Amai 操作你的设备：查看屏幕、打开应用和文件、运行命令、点击与输入。每台设备要在它自己的设置里允许，再在下面选择能做什么。「先问我」的操作会显示在助手面板上，没有人回答就不执行。',
      )}
    >
      <FormRow label={t('允许操作这台 Mac')} description={allowed ? stateText(control) : t('关着时，下面的授权对这台 Mac 都不起作用。')}>
        {(props) => <Switch {...props} checked={allowed} disabled={!control} onCheckedChange={(next) => set.mutate({ allowed: next })} />}
      </FormRow>
      {set.isError ? (
        <FormContent>
          <InlineError error={t('操作没有完成，请重试。')} />
        </FormContent>
      ) : null}
    </FormSection>
  )
}

function stateText(control: DeviceControl | undefined): string {
  switch (control?.state) {
    case DeviceControlState.READY:
      return t('已准备好。')
    case DeviceControlState.CONNECTING:
      return t('正在连接 Amai Hub…')
    default:
      return t('没有运行。')
  }
}

function DeviceSection({ device, control }: { device: Device; control: GetDeviceControlResponse }) {
  const client = useQueryClient()
  const set = useMutation({
    mutationFn: async ({ capability, mode }: { capability: DeviceCapability; mode: DeviceGrantMode }) => {
      await call(DeviceControlService.method.setDeviceGrant, { grant: { principal: AGENT_PRINCIPAL, deviceId: device.id, capability, mode } })
      await invalidate(client, DeviceControlService.method.getDeviceControl)
    },
  })
  const grants = grantsOn(control, device)
  const modeOf = (capability: DeviceCapability) =>
    set.isPending && set.variables.capability === capability ? set.variables.mode : (grants.find((grant) => grant.capability === capability)?.mode ?? DeviceGrantMode.UNSPECIFIED)
  return (
    <FormSection title={device.name} footer={limitation(attachment(control, device)?.capabilities)}>
      {CAPABILITIES.map((capability) => (
        <FormRow key={capability} label={capabilityName(capability)}>
          {(props) => (
            <Select
              {...props}
              value={String(modeOf(capability))}
              // 点击与输入要先看得到屏幕。
              disabled={capability === DeviceCapability.INPUT && modeOf(DeviceCapability.VIEW) === DeviceGrantMode.UNSPECIFIED}
              onValueChange={(mode) => set.mutate({ capability, mode: Number(mode) })}
              options={[
                { value: String(DeviceGrantMode.UNSPECIFIED), label: t('禁止') },
                { value: String(DeviceGrantMode.ASK), label: t('先问我') },
                // 任意命令不能设成直接执行。
                ...(capability === DeviceCapability.COMMAND ? [] : [{ value: String(DeviceGrantMode.ALLOW), label: t('直接允许') }]),
              ]}
            />
          )}
        </FormRow>
      ))}
      {set.isError ? (
        <FormContent>
          <InlineError error={t('操作没有完成，请重试。')} />
        </FormContent>
      ) : null}
    </FormSection>
  )
}

/** 授权之外，这台设备现在还缺什么。`undefined` 是没有连着。 */
function limitation(able: readonly DeviceCapability[] | undefined): string | undefined {
  if (!able) return t('现在没有连着，或者没有允许操作。')
  if (!able.includes(DeviceCapability.VIEW)) return t('它没有屏幕录制权限，看不到屏幕。')
  if (!able.includes(DeviceCapability.INPUT)) return t('它没有辅助功能权限，不能点击与输入。')
  return undefined
}

function capabilityName(capability: (typeof CAPABILITIES)[number]): string {
  switch (capability) {
    case DeviceCapability.VIEW:
      return t('查看窗口与屏幕')
    case DeviceCapability.OPEN:
      return t('打开应用、文件与网址')
    case DeviceCapability.COMMAND:
      return t('运行命令')
    case DeviceCapability.INPUT:
      return t('点击、滚动与键盘输入')
  }
}
