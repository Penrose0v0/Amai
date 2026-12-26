/** 让某一个方法失败，其余照常：断开 Hub 会让所有调用一起失败，看不出页面是不是只处理了该处理的那一处。 */
import type { DescMethodUnary } from '@bufbuild/protobuf'
import { Code, ConnectError } from '@connectrpc/connect'
import { vi } from 'vitest'
import { backend } from '@/lib/backend'

/** 从现在起 `method` 总是失败，直到调用返回的函数。在 `renderWithMock` 之后用。 */
export function failing(method: DescMethodUnary, error = new ConnectError('internal', Code.Internal)): () => void {
  const { transport } = backend()
  const unary = transport.unary.bind(transport)
  const spy = vi.spyOn(transport, 'unary').mockImplementation((called, ...rest) => ((called as DescMethodUnary) === method ? Promise.reject(error) : unary(called, ...rest)))
  return () => spy.mockRestore()
}
