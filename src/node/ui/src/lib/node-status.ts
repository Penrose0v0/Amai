/** 这台设备此刻的状态（采集、连接、权限、问题）。Node 在变化时发来完整的新状态，不用轮询。 */
import { useSyncExternalStore } from 'react'
import { HubPhase, NodeService, type HubConnection, type NodeStatus } from '@/gen/amai/node/v1/node_pb'
import { watch } from './streams'

let status: NodeStatus | undefined
let following: AbortController | undefined
const listeners = new Set<() => void>()

/** 第一次有人要看时开始跟随，之后一直跟到窗口关闭：状态很少变化，断开重连比一直开着更费事。 */
function follow(): void {
  if (following) return
  following = new AbortController()
  void watch(NodeService.method.watchStatus, {
    input: () => ({}),
    signal: following.signal,
    onMessage: (message) => {
      status = message.status
      for (const listener of listeners) listener()
    },
  })
}

function subscribe(listener: () => void): () => void {
  listeners.add(listener)
  follow()
  return () => listeners.delete(listener)
}

/** 不在组件里时这样跟着：已经有的状态马上给一次，之后每变一次给一次。返回停止跟随的函数。 */
export function followNodeStatus(listener: (status: NodeStatus) => void): () => void {
  const report = () => {
    if (status) listener(status)
  }
  report()
  return subscribe(report)
}

/** 还没有收到第一条时为 undefined。 */
export function useNodeStatus(): NodeStatus | undefined {
  return useSyncExternalStore(subscribe, () => status)
}

/**
 * 连着的另一台设备上的 Hub，但它太旧，收不下这台设备的记录。那边已有的内容照常能看，只是不再有这台设备的新内容：不说原因的话，
 * 看起来像是没有在记录。
 */
export function useOutdatedHub(): HubConnection | undefined {
  const hub = useNodeStatus()?.hub
  return hub?.phase === HubPhase.CONNECTED && hub.needsUpdate ? hub : undefined
}

/** 只给测试用：各个用例之间不共享状态。 */
export function resetNodeStatus(): void {
  following?.abort()
  following = undefined
  status = undefined
}
