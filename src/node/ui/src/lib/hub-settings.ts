/** 保存在 Hub 上的设置与密钥（amai.v1.SettingsService）：读取，以及只改其中几项。 */
import { create, type MessageInitShape } from '@bufbuild/protobuf'
import { Code, ConnectError } from '@connectrpc/connect'
import { useMutation, useQuery, useQueryClient, type QueryClient } from '@tanstack/react-query'
import { GetSettingsResponseSchema, type HostSettingsSchema, type SecretName, SettingsService, type UpdateSettingsResponse } from '@/gen/amai/v1/settings_pb'
import { StatusService } from '@/gen/amai/v1/status_pb'
import { call, invalidate, rpcQuery } from './rpc'

const query = () => rpcQuery(SettingsService.method.getSettings, {})

/** 当前的设置，以及由它推出的状态（记忆引擎、向量服务）。别的设备改了也会跟着更新。 */
export function useHubSettings() {
  return useQuery(query())
}

export interface HubSettingsChange {
  /** 要改的字段，写法同 `UpdateSettingsRequest.update_mask`：`memory_generation_enabled`、`assistant.screen_user_input`。 */
  paths: readonly string[]
  settings: MessageInitShape<typeof HostSettingsSchema>
}

/**
 * 只改给出的几项。Hub 用版本号发现同时进行的修改；别处改的是别的字段，不必让用户重来：读到新的版本号再写一次。
 */
export async function updateHubSettings(client: QueryClient, { paths, settings }: HubSettingsChange): Promise<UpdateSettingsResponse> {
  const write = async () => {
    const { version } = await call(SettingsService.method.getSettings, {})
    return call(SettingsService.method.updateSettings, { settings, updateMask: { paths: [...paths] }, expectedVersion: version })
  }
  const saved = await write().catch((error: unknown) => {
    if (ConnectError.from(error).code !== Code.Aborted) throw error
    return write()
  })
  // 变更订阅稍后也会让它重读；先换上，保存完成时界面已经是新的内容。
  client.setQueryData(query().queryKey, (current) => {
    const { $typeName: _, ...state } = saved
    return create(GetSettingsResponseSchema, { ...state, ...(current?.updateTime ? { updateTime: current.updateTime } : {}) })
  })
  return saved
}

export function useUpdateHubSettings() {
  const client = useQueryClient()
  return useMutation({ mutationFn: (change: HubSettingsChange) => updateHubSettings(client, change) })
}

/** 各个密钥有没有保存，以及掩码。明文只能写入，读不回来。 */
export function useSecrets() {
  return useQuery(rpcQuery(SettingsService.method.listSecrets, {}))
}

/** 保存一个密钥；不给 `value` 就是删除。Hub 不为密钥发变更通知，由这里让取决于它的状态重读。 */
export async function writeSecret(client: QueryClient, name: SecretName, value?: string): Promise<void> {
  if (value === undefined) await call(SettingsService.method.deleteSecret, { name })
  else await call(SettingsService.method.setSecret, { name, value })
  await invalidate(client, SettingsService, StatusService)
}
