/**
 * 屏幕记录的排版：按时间分组的缩略图，与有关键词时的一列结果。
 *
 * 每一项的位置都由宽度算出来，不用先画再量：滚动条从一开始就是对的，只需要渲染看得见的那几行，跳到任何一条都不必等中间的
 * 内容画出来。代价是缩略图与列表行的高度固定，文字放不下时截断，不会撑高。
 */
import type { ObservationHit } from '@/gen/amai/v1/observation_pb'
import { LAYOUT } from '@/components/layout'
import { startOfDay, toDate } from '@/lib/format'
import type { ListMove } from '@/lib/list-navigation'

export interface Placement {
  key: string
  /** 离内容顶部的距离。 */
  top: number
  height: number
}

export interface PlacedHeading extends Placement {
  kind: 'heading'
  /** 这一组的起点：那个小时或那一天的开始。 */
  start: Date
}

export interface PlacedRecord extends Placement {
  kind: 'record'
  hit: ObservationHit
  left: number
  width: number
}

export interface RecordLayout {
  /** 自上而下、同一行自左向右。 */
  items: readonly (PlacedHeading | PlacedRecord)[]
  height: number
}

// 分组

export interface HitGroup {
  start: Date
  hits: ObservationHit[]
}

/** 检索的范围在同一天之内时按小时分组，跨天时按日期。保持传入的先后。 */
export function groupHits(hits: readonly ObservationHit[], byHour: boolean): HitGroup[] {
  const groups = new Map<number, HitGroup>()
  for (const hit of hits) {
    const seen = toDate(hit.lastSeen) ?? new Date(0)
    const start = byHour ? startOfHour(seen) : startOfDay(seen)
    const group = groups.get(start.getTime())
    if (group) group.hits.push(hit)
    else groups.set(start.getTime(), { start, hits: [hit] })
  }
  return [...groups.values()]
}

function startOfHour(date: Date): Date {
  return new Date(date.getFullYear(), date.getMonth(), date.getDate(), date.getHours())
}

// 缩略图

const TILE_MIN = 196
const TILE_MAX = 340
const GAP = LAYOUT.cardSpacing
const HEADING_HEIGHT = 22
const HEADING_GAP = 10
const GROUP_GAP = 24

/** 一张缩略图卡片里的尺寸。文字的高度按两个平台里较高的行距留。 */
export const TILE = {
  padding: 6,
  previewGap: 6,
  textHeight: 34,
} as const

/** 画面的宽高比。 */
const PREVIEW_RATIO = 10 / 16

export function gridColumns(width: number): number {
  return Math.max(1, Math.floor((width + GAP) / (TILE_MIN + GAP)))
}

export function tilePreviewHeight(tileWidth: number): number {
  return Math.round((tileWidth - 2 * TILE.padding) * PREVIEW_RATIO)
}

/** `width` 是内容区去掉边距之后的宽度。 */
export function placeGrid(groups: readonly HitGroup[], width: number): RecordLayout {
  const columns = gridColumns(width)
  const tile = Math.min(TILE_MAX, Math.floor((width - (columns - 1) * GAP) / columns))
  const height = tilePreviewHeight(tile) + 2 * TILE.padding + TILE.previewGap + TILE.textHeight
  const items: (PlacedHeading | PlacedRecord)[] = []
  let top = 0
  for (const { start, hits } of groups) {
    if (top > 0) top += GROUP_GAP
    items.push({ kind: 'heading', key: `heading-${start.getTime()}`, start, top, height: HEADING_HEIGHT })
    top += HEADING_HEIGHT + HEADING_GAP
    hits.forEach((hit, index) => {
      const row = Math.floor(index / columns)
      items.push({ kind: 'record', key: hit.id, hit, top: top + row * (height + GAP), left: (index % columns) * (tile + GAP), width: tile, height })
    })
    top += Math.ceil(hits.length / columns) * (height + GAP) - GAP
  }
  return { items, height: top }
}

// 检索结果

/** 一行的高度：144 宽的画面加上下各 10 的内边距，旁边的文字最多三行摘录，也放得下。 */
export const LIST_ROW = { height: 110, previewWidth: 144, previewHeight: 144 * PREVIEW_RATIO } as const

export function placeList(hits: readonly ObservationHit[], width: number): RecordLayout {
  return {
    items: hits.map((hit, index) => ({ kind: 'record', key: hit.id, hit, top: index * LIST_ROW.height, left: 0, width, height: LIST_ROW.height })),
    height: hits.length * LIST_ROW.height,
  }
}

// 在排好的内容里找

/** 与 `from`–`to` 这一段相交的那些项。 */
export function visibleItems<Item extends Placement>(items: readonly Item[], from: number, to: number): Item[] {
  // 项按位置排列：二分找到第一个露出来的，再往下取到这一段的末尾。
  let low = 0
  let high = items.length
  while (low < high) {
    const middle = (low + high) >> 1
    const item = items[middle]!
    if (item.top + item.height <= from) low = middle + 1
    else high = middle
  }
  let end = low
  while (end < items.length && items[end]!.top < to) end += 1
  return items.slice(low, end)
}

/**
 * 方向键从 `current` 出发落在哪一条：左右是前后一条，上下是上一排、下一排里最靠近的那一张。没有选择时，往后是第一条；
 * 到头了不绕回去。没有可去的地方时为 undefined。
 */
export function neighbour({ items }: RecordLayout, current: string | undefined, direction: ListMove): PlacedRecord | undefined {
  const records = items.filter((item) => item.kind === 'record')
  const index = records.findIndex((record) => record.key === current)
  const forward = direction === 'next' || direction === 'down'
  const from = records[index]
  if (!from) return forward ? records[0] : undefined
  if (direction === 'next' || direction === 'previous') return records[index + (forward ? 1 : -1)]
  const adjacent = forward ? records.slice(index + 1).find((record) => record.top > from.top) : records.slice(0, index).findLast((record) => record.top < from.top)
  if (!adjacent) return undefined
  // 分组的最后一排常常不满：落在这一排里离得最近的那一张上。
  return records.filter((record) => record.top === adjacent.top).reduce((best, record) => (Math.abs(record.left - from.left) < Math.abs(best.left - from.left) ? record : best))
}
