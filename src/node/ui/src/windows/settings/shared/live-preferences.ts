/**
 * 会在别处改变的偏好：登录项在系统设置里也能关掉，Markdown 导出每 10 分钟写一次。显示它们的页面打开时、窗口重新激活时
 * 都重读，开着的时候每分钟读一次。
 */
import { useQuery } from '@tanstack/react-query'
import { useEffect } from 'react'
import { NodeService } from '@/gen/amai/node/v1/node_pb'
import { rpcQuery } from '@/lib/rpc'

export function useLivePreferences() {
  const query = useQuery({ ...rpcQuery(NodeService.method.getPreferences, {}), staleTime: 0, refetchInterval: 60_000 })
  const { refetch } = query
  useEffect(() => {
    const reread = () => void refetch()
    window.addEventListener('focus', reread)
    return () => window.removeEventListener('focus', reread)
  }, [refetch])
  return query
}
