/**
 * 随时在变、又不在变更订阅里的几样。只在显示它们的页面打开时按各自的节奏读：页面关掉（或窗口被遮住）就停。
 */
import { NodeService } from '@/gen/amai/node/v1/node_pb'
import { PrivacyService } from '@/gen/amai/v1/privacy_pb'
import { StatusService } from '@/gen/amai/v1/status_pb'
import { rpcQuery } from '@/lib/rpc'

/** 采集的计数。本机的读取，很便宜。 */
export const captureMetrics = () => ({ ...rpcQuery(NodeService.method.getCaptureMetrics, {}), staleTime: 0, refetchInterval: 2_000 })

/** 记忆生成的进度。 */
export const hubStatus = () => ({ ...rpcQuery(StatusService.method.getStatus, {}), staleTime: 0, refetchInterval: 10_000 })

/** 感知数据的数量与大小。Hub 要数一遍表，不能太勤。 */
export const storeStatistics = () => ({ ...rpcQuery(PrivacyService.method.getStatistics, {}), staleTime: 0, refetchInterval: 30_000 })
