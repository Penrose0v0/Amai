/**
 * 屏幕记录的画面。图像不经过 RPC，直接用地址交给 `<img>`：浏览器负责排队、解码与回收，页面只持有正在显示的那几张。
 *
 * 地址的形状在三种环境里相同：`<标识>?max_height=<像素>`，前缀由 `Backend` 给出（docs/node-architecture.md §4.2）。
 * 响应带 `no-store`，不会留在网页视图的磁盘缓存里。
 *
 * 助手对话里的图片走同一条路，由 Node 向 Agent 要：`agent/<对话>?file=<标识>` 或 `?path=<路径>`。
 */
import { useSyncExternalStore } from 'react'
import { backend } from './backend'

/** 界面里用到的几档高度：同一档的地址相同，网页视图可以复用已经解码的图像。 */
export const IMAGE_HEIGHT = {
  /** 活动页里的一排小图。 */
  strip: 200,
  /** 屏幕记录的列表。 */
  tile: 360,
  /** 活动的检查器。 */
  preview: 720,
  /** 屏幕记录的检查器与放大查看。 */
  full: 1440,
} as const

let epoch = 0
const listeners = new Set<() => void>()

/**
 * 用户删除了一段时间之后调用：网页视图可能还在内存里留着旧的图像，换一个地址让它重新取，已删除的就显示不出来了。
 */
export function forgetImages(): void {
  epoch += 1
  for (const listener of listeners) listener()
}

export function useImageEpoch(): number {
  return useSyncExternalStore(subscribe, () => epoch)
}

function subscribe(listener: () => void): () => void {
  listeners.add(listener)
  return () => listeners.delete(listener)
}

export function observationImageUrl(id: string, maxHeight: number): string {
  return backend().imageUrl(imageTarget(id, maxHeight))
}

function imageTarget(id: string, maxHeight: number): string {
  const version = epoch === 0 ? '' : `&v=${epoch}`
  return `${id}?max_height=${maxHeight}${version}`
}

/** 用户随问题发送的一张图片。 */
export function sentImageUrl(session: string, file: string): string {
  return backend().imageUrl(`agent/${session}?file=${encodeURIComponent(file)}`)
}

/** 回答里用路径写的一张图片：在 Agent 所在的机器上，能不能取由它决定。 */
export function shownImageUrl(session: string, path: string): string {
  return backend().imageUrl(`agent/${session}?path=${encodeURIComponent(path)}`)
}

/** 没有画面的原因。 */
export type ImageIssue =
  /** 没有保存过画面。 */
  | 'none'
  /** 画面上有定位不了的敏感内容，没有保存。 */
  | 'withheld'
  /** 过了保留期限。 */
  | 'expired'
  /** 图像损坏，读不出来。 */
  | 'unreadable'
  /** 不知道原因，或暂时取不到。 */
  | 'unavailable'

/** 图像没有显示出来时问一次原因；`stored` 是现在取得到了。Node 没有转交原因时只说明取不到，不猜。 */
export async function imageIssue(id: string, maxHeight: number, signal: AbortSignal): Promise<ImageIssue | 'stored'> {
  const reason = await backend().imageFailure(imageTarget(id, maxHeight), signal)
  switch (reason) {
    case 'stored':
    case 'none':
    case 'withheld':
    case 'expired':
    case 'unreadable':
      return reason
    case 'fileMissing':
      return 'expired'
    default:
      return 'unavailable'
  }
}
