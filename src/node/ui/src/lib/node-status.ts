/** 这台设备此刻的状态（采集、连接、权限、问题）。Node 在变化时发来完整的新状态，不用轮询。 */
import { useSyncExternalStore } from 'react'
import { NodeService, type NodeStatus } from '@/gen/amai/node/v1/node_pb'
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

/** 还没有收到第一条时为 undefined。 */
export function useNodeStatus(): NodeStatus | undefined {
  return useSyncExternalStore(subscribe, () => status)
}

/** 只给测试用：各个用例之间不共享状态。 */
export function resetNodeStatus(): void {
  following?.abort()
  following = undefined
  status = undefined
}
