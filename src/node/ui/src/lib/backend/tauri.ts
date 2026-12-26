/**
 * 应用内的通路：Connect 的请求与响应经 Tauri 的 IPC 传递，字节原样，不经过网络，也没有令牌。
 *
 * 与外壳的约定（src/node/app 的 `node_call`、`node_cancel` 与 `amai-image` 协议）：
 *
 * - `invoke('node_call', 请求体, { headers })`，头里有 `x-amai-path`（"/amai.v1.X/Y"）、`x-amai-headers`（请求头的 JSON）、
 *   `x-amai-id`（唯一编号）；流式调用另有 `x-amai-channel`（Channel 的标识，Tauri 的写法 "__CHANNEL__:<编号>"）。
 * - 单次调用返回一帧：`[u32 小端头长][UTF-8 JSON {status, headers}][响应体]`。
 * - 流式调用经 Channel：第一条是同样格式的头（没有响应体），之后每条是一块响应体，空的一条表示结束。
 * - `invoke('node_cancel', { id })` 取消，已经结束的编号忽略。
 */
import { createConnectTransport } from '@connectrpc/connect-web'
import { Channel, invoke } from '@tauri-apps/api/core'
import { platform } from '@/lib/platform'
import { readImageFailure, type Backend } from '.'

/** Connect 只用来拼路径，请求不会真的发到这里。 */
const BASE_URL = 'http://node.invalid'

export function createTauriBackend(): Backend {
  // WebView2 不认自定义协议的写法，Tauri 在那里换成 http 的子域名。
  const images = platform() === 'windows' ? 'http://amai-image.localhost/' : 'amai-image://localhost/'
  return {
    transport: createConnectTransport({ baseUrl: BASE_URL, useBinaryFormat: true, fetch: nodeFetch }),
    imageUrl: (target) => images + target,
    imageFailure: (target, signal) => readImageFailure(images + target, signal),
  }
}

let nextId = 0

/** 符合 fetch 形状的 IPC 调用。Connect 的客户端除了它不知道自己运行在哪里。 */
export const nodeFetch: typeof fetch = async (input, init) => {
  const signal = init?.signal ?? undefined
  signal?.throwIfAborted()

  // 不经 `new Request`：它会改写请求头（有的不许设置），这里需要原样交给 Node。
  const url = new URL(input instanceof Request ? input.url : input)
  const requestHeaders = Object.fromEntries(new Headers(init?.headers))
  const id = String(++nextId)
  const headers: Record<string, string> = {
    'x-amai-path': url.pathname,
    'x-amai-headers': JSON.stringify(requestHeaders),
    'x-amai-id': id,
  }
  const body = new Uint8Array(await new Response(init?.body).arrayBuffer())
  signal?.throwIfAborted()
  if (requestHeaders['content-type']?.startsWith('application/connect+')) return callStream(id, headers, body, signal)
  const call = callUnary(headers, body)
  if (!signal) return call

  // 取消之后不再等 Node 的答复：界面已经不要这个结果了。
  return new Promise<Response>((resolve, reject) => {
    const abort = () => {
      cancel(id)
      reject(signal.reason as Error)
    }
    signal.addEventListener('abort', abort, { once: true })
    call.then(resolve, reject).finally(() => signal.removeEventListener('abort', abort))
  })
}

async function callUnary(headers: Record<string, string>, body: Uint8Array): Promise<Response> {
  const frame = await invoke<ArrayBuffer>('node_call', body, { headers })
  const { head, rest } = parseFrame(frame)
  return new Response(rest, head)
}

function callStream(id: string, headers: Record<string, string>, body: Uint8Array, signal: AbortSignal | undefined): Promise<Response> {
  return new Promise((resolve, reject) => {
    let controller: ReadableStreamDefaultController<Uint8Array> | undefined
    let finished = false
    // 与 fetch 相同：取消既结束等待，也让正在读的响应体出错。
    const abort = () => {
      cancel(id)
      finish(signal?.reason as Error)
    }
    signal?.addEventListener('abort', abort, { once: true })
    const finish = (error?: Error) => {
      if (finished) return
      finished = true
      signal?.removeEventListener('abort', abort)
      if (!controller) reject(error ?? new Error('the call ended without a response'))
      else if (error) controller.error(error)
      else controller.close()
    }

    const channel = new Channel<ArrayBuffer>()
    channel.onmessage = (message) => {
      if (finished) return
      if (controller) {
        if (message.byteLength === 0) finish()
        else controller.enqueue(new Uint8Array(message))
        return
      }
      try {
        const { head } = parseFrame(message)
        const stream = new ReadableStream<Uint8Array>({
          start: (started) => {
            controller = started
          },
          cancel: () => {
            finished = true
            signal?.removeEventListener('abort', abort)
            cancel(id)
          },
        })
        resolve(new Response(stream, head))
      } catch (error) {
        finish(asError(error))
      }
    }
    invoke('node_call', body, { headers: { ...headers, 'x-amai-channel': channel.toJSON() } }).catch((error: unknown) => finish(asError(error)))
  })
}

function cancel(id: string): void {
  // 这次调用可能刚好已经结束：没有需要处理的。
  invoke('node_cancel', { id }).catch(() => undefined)
}

/** Tauri 的命令以字符串拒绝。 */
function asError(error: unknown): Error {
  return error instanceof Error ? error : new Error(String(error))
}

interface Head {
  status: number
  headers: Record<string, string>
}

function parseFrame(frame: ArrayBuffer): { head: Head; rest: ArrayBuffer } {
  if (frame.byteLength < 4) throw new Error('malformed response from the shell')
  const length = new DataView(frame).getUint32(0, true)
  if (4 + length > frame.byteLength) throw new Error('malformed response from the shell')
  const head = JSON.parse(new TextDecoder().decode(new Uint8Array(frame, 4, length))) as Head
  return { head, rest: frame.slice(4 + length) }
}
