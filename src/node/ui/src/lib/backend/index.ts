/**
 * 界面与 Node 之间的通路。三种环境给出同一个 `Backend`，页面代码不区分（docs/node-architecture.md §4.1）：
 *
 * - 应用内：Tauri 的 invoke 与自定义协议（tauri.ts）；
 * - 开发时连接真的 Node：`amai-node-probe serve` 的回环服务（loopback.ts）；
 * - 只看界面：浏览器里的模拟数据（src/mock）。
 *
 * 后两种只在开发构建里存在。
 */
import type { Transport } from '@connectrpc/connect'

export interface Backend {
  readonly transport: Transport
  /** 一张画面的地址。`target` 是 `<感知数据标识>?max_height=<像素>`，三种环境只是前缀（与令牌）不同。 */
  imageUrl(target: string): string
  /** 画面没有显示出来时问一次原因：Hub 给出的那个词（"withheld"、"expired"……），现在取得到时是 "stored"，问不到时为 null。 */
  imageFailure(target: string, signal: AbortSignal): Promise<string | null>
}

/** 原因在图像响应的 `X-Amai-Image-Unavailable` 头里（应用内与回环服务相同）。 */
export async function readImageFailure(url: string, signal: AbortSignal): Promise<string | null> {
  try {
    const response = await fetch(url, { signal })
    void response.body?.cancel()
    return response.ok ? 'stored' : response.headers.get('x-amai-image-unavailable')
  } catch {
    // 跨源读不到（没有允许的响应头）与取消都走到这里。
    signal.throwIfAborted()
    return null
  }
}

let current: Backend | undefined

export function backend(): Backend {
  if (!current) throw new Error('backend() was called before connectBackend()')
  return current
}

/** 只给启动代码与测试用。 */
export function setBackend(value: Backend): void {
  current = value
}

export async function connectBackend(): Promise<Backend> {
  setBackend(await createBackend())
  return backend()
}

async function createBackend(): Promise<Backend> {
  const { isTauri } = await import('@tauri-apps/api/core')
  if (isTauri()) return (await import('./tauri')).createTauriBackend()
  if (import.meta.env.VITE_DEV_BACKENDS === '1') {
    const loopback = (await import('./loopback')).createLoopbackBackend()
    if (loopback) return loopback
    return (await import('@/mock/backend')).createMockBackend(new URLSearchParams(location.search))
  }
  throw new Error('The interface has to run inside the Amai app.')
}
