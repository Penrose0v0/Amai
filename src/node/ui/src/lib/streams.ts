/** 长期保持的服务端流：断开后自动重连，直到取消。 */
import type { DescMessage, DescMethodServerStreaming, MessageInitShape, MessageShape } from '@bufbuild/protobuf'
import { Code, ConnectError } from '@connectrpc/connect'
import { useEffect, useEffectEvent } from 'react'
import { backend } from './backend'

const FIRST_RETRY = 500
const LAST_RETRY = 15_000

interface WatchOptions<I extends DescMessage, O extends DescMessage> {
  /** 每次（重新）连接时取一次请求：从上次的游标继续。 */
  input: () => MessageInitShape<I>
  onMessage: (message: MessageShape<O>) => void
  signal: AbortSignal
}

/**
 * 跟着一条流，直到 `signal` 取消。流正常结束与出错都会重连：Node 重新启动、电脑睡眠醒来之后不用用户刷新页面。
 * 方法不存在或没有权限时不再重试——那是界面与 Node 的版本不一致，重试也不会好。
 */
export async function watch<I extends DescMessage, O extends DescMessage>(
  method: DescMethodServerStreaming<I, O>,
  { input, onMessage, signal }: WatchOptions<I, O>,
): Promise<void> {
  let retry = FIRST_RETRY
  while (!signal.aborted) {
    try {
      const response = await backend().transport.stream(method, signal, undefined, undefined, once(input()))
      for await (const message of response.message) {
        retry = FIRST_RETRY
        onMessage(message)
      }
    } catch (error) {
      const code = ConnectError.from(error).code
      if (code === Code.Unimplemented || code === Code.PermissionDenied) {
        console.error(`${method.parent.typeName}/${method.name} is not available: ${Code[code]}`)
        return
      }
    }
    await delay(retry, signal)
    retry = Math.min(retry * 2, LAST_RETRY)
  }
}

async function* once<T>(value: T): AsyncIterable<T> {
  yield await Promise.resolve(value)
}

function delay(milliseconds: number, signal: AbortSignal): Promise<void> {
  return new Promise((resolve) => {
    if (signal.aborted) return resolve()
    const done = () => {
      clearTimeout(timer)
      signal.removeEventListener('abort', done)
      resolve()
    }
    const timer = setTimeout(done, milliseconds)
    signal.addEventListener('abort', done)
  })
}

/** 组件存在期间跟着一条流。`onMessage` 总是最新的那个闭包，换了也不会重新连接。 */
export function useWatch<I extends DescMessage, O extends DescMessage>(
  method: DescMethodServerStreaming<I, O>,
  input: MessageInitShape<I>,
  onMessage: (message: MessageShape<O>) => void,
): void {
  const receive = useEffectEvent(onMessage)
  const request = useEffectEvent(() => input)
  useEffect(() => {
    const controller = new AbortController()
    void watch(method, { input: () => request(), onMessage: (message) => receive(message), signal: controller.signal })
    return () => controller.abort()
  }, [method])
}
