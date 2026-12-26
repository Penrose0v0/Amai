import { Code, ConnectError } from '@connectrpc/connect'
import { QueryClient } from '@tanstack/react-query'

/** 连接一时不通：Node 或 Hub 正在启动、网络切换。其他错误再试也是同样的结果。 */
function isTemporary(error: unknown): boolean {
  const code = ConnectError.from(error).code
  return code === Code.Unavailable || code === Code.DeadlineExceeded
}

export function createQueryClient(): QueryClient {
  return new QueryClient({
    defaultOptions: {
      queries: {
        // 内容变了由变更订阅告诉我们（changes.ts），没有变更就一直算新的：不按时间过期，也不在切回窗口时重读。
        staleTime: Infinity,
        refetchOnWindowFocus: false,
        refetchOnReconnect: false,
        // 对面是本机的 Node，与电脑有没有连上网络无关：不能因为断网就把请求挂起。
        networkMode: 'always',
        retry: (failures, error) => failures < 2 && isTemporary(error),
        // 只盖过一闪而过的中断，不到一秒就说明连不上；之后连上了会整体重读（changes.ts），不靠重试。
        retryDelay: (failures) => 200 * 3 ** failures,
      },
      mutations: { networkMode: 'always', retry: false },
    },
  })
}
