/** 这一天的屏幕记录整理到哪里了，或为什么没有整理。只看状态与时刻，不读内容。 */
import type { HubConnection } from '@/gen/amai/node/v1/node_pb'

export type DayStatus =
  /** 今天的记录还留在这台设备上：另一台设备上的 Hub 太旧，收不下。 */
  | { kind: 'hub-outdated'; hub: HubConnection }
  /** 今天暂停着记录。 */
  | { kind: 'paused' }
  /** 有还没整理成活动的屏幕记录。`since` 是最后一条活动结束的时刻；一条都没有时为 undefined。 */
  | { kind: 'pending'; since: Date | undefined }
  /** 有屏幕记录，但记忆生成没有开启，不会再整理。 */
  | { kind: 'generation-off' }

/** 最后一条活动与最新的屏幕记录相差在这个范围里，算是已经整理完：两边的边界本来就不会完全对齐。 */
const PENDING_SLACK = 3 * 60_000

export interface DayFacts {
  /** 这一天的 0 点。 */
  day: Date
  isToday: boolean
  /** 全部活动（含占位的时段）里最晚的结束时刻。 */
  lastActivityEnd: Date | undefined
  /** 这一天最新一条屏幕记录的时刻。没有屏幕记录、查不出来时都是 undefined，不下结论。 */
  latestObservation: Date | undefined
  /** 不知道时为 undefined。 */
  generationEnabled: boolean | undefined
  /** 记忆生成已经整理到的时刻。 */
  processedUntil: Date | undefined
  recordingPaused: boolean
  /** 见 `useOutdatedHub`。 */
  outdatedHub: HubConnection | undefined
}

export function dayStatus(facts: DayFacts): DayStatus | undefined {
  const { day, isToday, lastActivityEnd, latestObservation, generationEnabled, processedUntil, recordingPaused, outdatedHub } = facts
  // 等多久都不会来，别的情况都轮不到它们来解释。
  if (isToday && outdatedHub) return { kind: 'hub-outdated', hub: outdatedHub }
  if (latestObservation && latestObservation.getTime() - (lastActivityEnd ?? day).getTime() > PENDING_SLACK) {
    if (generationEnabled === false) return { kind: 'generation-off' }
    // 已经整理过那一刻、却没有形成活动（例如太短）：不算待整理。
    if (!processedUntil || processedUntil < latestObservation) return { kind: 'pending', since: lastActivityEnd }
  }
  return isToday && recordingPaused ? { kind: 'paused' } : undefined
}
