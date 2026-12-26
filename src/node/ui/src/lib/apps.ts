/**
 * 应用的名称与图标。记录里存的是应用标识，名称与图标由 Node 在本机查（GetAppInfo）。
 *
 * 一页里有几十处用到同一批应用：同一帧里要的标识攒成一次调用，结果留到窗口关闭——应用的数量有限，图标每个几 KB。
 */
import { useSyncExternalStore } from 'react'
import { NodeService } from '@/gen/amai/node/v1/node_pb'
import { call } from './rpc'

interface AppInfo {
  name: string
  /** 图标的地址；没有图标或本机没有装这个应用时为空。 */
  icon: string | undefined
}

/** 契约规定的一次至多查询的个数。 */
const BATCH = 100

const known = new Map<string, AppInfo | 'missing' | 'requested'>()
const waiting = new Set<string>()
const listeners = new Set<() => void>()
let version = 0
let timer: ReturnType<typeof setTimeout> | undefined

function subscribe(listener: () => void): () => void {
  listeners.add(listener)
  return () => listeners.delete(listener)
}

function request(id: string): void {
  if (known.has(id)) return
  known.set(id, 'requested')
  waiting.add(id)
  timer ??= setTimeout(() => void load(), 0)
}

async function load(): Promise<void> {
  timer = undefined
  const ids = [...waiting]
  waiting.clear()
  for (let start = 0; start < ids.length; start += BATCH) {
    const batch = ids.slice(start, start + BATCH)
    try {
      const { apps } = await call(NodeService.method.getAppInfo, { appIds: batch })
      for (const id of batch) known.set(id, 'missing')
      for (const app of apps) known.set(app.appId, { name: app.name === '' ? fallbackAppName(app.appId) : app.name, icon: iconUrl(app.iconPng) })
    } catch {
      // 查不到只影响图标：先用标识里的名称，下次有组件要用时再查。
      for (const id of batch) known.delete(id)
      continue
    }
    version += 1
    for (const listener of listeners) listener()
  }
}

function iconUrl(png: Uint8Array): string | undefined {
  // 生成代码里的字节数组可能背靠共享内存的类型；这里只会是普通的。
  return png.length === 0 ? undefined : URL.createObjectURL(new Blob([png as Uint8Array<ArrayBuffer>], { type: 'image/png' }))
}

function lookup(id: string): AppInfo | undefined {
  const found = known.get(id)
  return typeof found === 'object' ? found : undefined
}

/** 这些应用的名称与图标。还没有查到时先给出从标识里得到的名称，查到之后重新渲染。 */
export function useApps(ids: readonly string[]): { id: string; name: string; icon: string | undefined }[] {
  useSyncExternalStore(subscribe, () => version)
  return ids.map((id) => {
    if (id !== '') request(id)
    const app = lookup(id)
    return { id, name: app?.name ?? fallbackAppName(id), icon: app?.icon }
  })
}

const GENERIC = new Set(['desktop', 'mac', 'macos', 'osx', 'app', 'client', 'ios', 'helper'])

/**
 * 本机没有装的应用：从标识里取一个像名字的部分。最后一段常常只是平台名（`com.figma.Desktop`），这时用前一段。
 * 不含点的已经是名称（旧数据、Windows 的程序名）。
 */
export function fallbackAppName(id: string): string {
  if (!id.includes('.') || id.includes(' ')) return id.replace(/\.exe$/i, '')
  const parts = id.replace(/\.exe$/i, '').split('.')
  let name = parts.at(-1) ?? id
  if (GENERIC.has(name.toLowerCase()) && parts.length >= 2) name = parts.at(-2) ?? name
  return name.charAt(0).toUpperCase() + name.slice(1)
}

/** 只给测试用：各个用例之间不共享查到的结果。 */
export function resetApps(): void {
  known.clear()
  waiting.clear()
  clearTimeout(timer)
  timer = undefined
}
