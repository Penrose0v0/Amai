/** 正在修改的保留期限。天数按输入的样子留着：删空了重新填时不能变成 0。 */
export interface RetentionDraft {
  forever: boolean
  days: string
}

/** 比它更久就选永久保留。Hub 用天数推算截止的时刻，大得离谱的数会溢出，反而把全部内容当成过期。 */
export const MAX_RETENTION_DAYS = 3650

/** `saved` 是已经保存的天数，undefined 表示永久保留。 */
export function retentionDraft(saved: number | undefined, defaultDays: number): RetentionDraft {
  return { forever: saved === undefined, days: String(saved ?? defaultDays) }
}

/** 要保存的天数；永久保留是 undefined。 */
export function draftDays({ forever, days }: RetentionDraft): number | undefined {
  return forever ? undefined : Number(days)
}

export function isRetentionDays(days: number | undefined): boolean {
  return days === undefined || (days >= 1 && days <= MAX_RETENTION_DAYS)
}

/** 新的期限会不会删掉现在还留着的内容。 */
export function shortens(saved: number | undefined, days: number | undefined): boolean {
  return days !== undefined && (saved === undefined || days < saved)
}
