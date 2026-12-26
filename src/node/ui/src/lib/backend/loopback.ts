/**
 * 开发与端到端测试时连接真的 Node：`amai-node-probe serve` 在回环地址上的服务（src/node/probe/src/serve.rs）。只在开发构建里存在。
 *
 * - 由它直接提供页面（`--assets <构建好的页面>`）：打开它给出的链接 `http://127.0.0.1:<端口>/index.html#token=<令牌>`。
 * - 页面由 Vite 开发服务给出（`--origin http://localhost:5173`）：再用 `node` 参数说明服务在哪里，
 *   `http://localhost:5173/index.html?node=http://127.0.0.1:<端口>#token=<令牌>`。
 */
import { Code, ConnectError } from '@connectrpc/connect'
import { createConnectTransport } from '@connectrpc/connect-web'
import { readImageFailure, type Backend } from '.'

const STORAGE_KEY = 'amai.node'

interface Session {
  origin: string
  token: string
}

/** 地址里没有令牌、之前也没有连接过时为 undefined（改用模拟数据）。 */
export function createLoopbackBackend(): Backend | undefined {
  const session = takeSession()
  if (!session) return undefined
  const { origin, token } = session
  // `<img>` 带不了请求头，令牌放在查询里。
  const imageUrl = (target: string) => `${origin}/images/${target}&token=${encodeURIComponent(token)}`
  return {
    transport: createConnectTransport({
      baseUrl: origin,
      useBinaryFormat: true,
      fetch: async (input, init) => {
        const headers = new Headers(init?.headers)
        headers.set('authorization', `Bearer ${token}`)
        const response = await fetch(input, { ...init, headers })
        // 令牌或来源不对时没有响应体，不是 Connect 的错误：说清楚是开发服务拒绝的，不要让人以为是 Hub 没有授权。
        if ((response.status === 401 || response.status === 403) && !response.headers.get('content-type')) {
          const reason = response.status === 401 ? 'rejected the token; open the link it printed again' : `does not accept pages from ${location.origin}`
          throw new ConnectError(`amai-node-probe ${reason}`, response.status === 401 ? Code.Unauthenticated : Code.PermissionDenied)
        }
        return response
      },
    }),
    imageUrl,
    imageFailure: (target, signal) => readImageFailure(imageUrl(target), signal),
  }
}

/** 令牌从地址栏里去掉，只留在这个标签页里：刷新之后还能用，关掉就没有了。 */
function takeSession(): Session | undefined {
  const token = new URLSearchParams(location.hash.slice(1)).get('token')
  if (token) {
    const origin = new URLSearchParams(location.search).get('node') ?? location.origin
    const session: Session = { origin: new URL(origin).origin, token }
    sessionStorage.setItem(STORAGE_KEY, JSON.stringify(session))
    history.replaceState(null, '', location.pathname + location.search)
    return session
  }
  // 明确要看模拟数据时不用上次的连接。
  if (new URLSearchParams(location.search).has('mock')) return undefined
  const saved = sessionStorage.getItem(STORAGE_KEY)
  return saved ? (JSON.parse(saved) as Session) : undefined
}
