/** 屏幕记录在界面上的写法：应用、时间、摘录，以及详情里的说明与技术细节。 */
import type { ObservationDetail, ObservationHit } from '@/gen/amai/v1/observation_pb'
import { formatDateTime, formatDateTimeRange, toDate } from '@/lib/format'
import { t } from '@/lib/i18n'

export function appName(record: { appName?: string | undefined; bundleId?: string | undefined }): string {
  return record.appName || record.bundleId || t('未知应用')
}

/** 同样的内容连续出现时是一段时间，否则是一个时刻。 */
export function occurrenceSpan(hit: ObservationHit): { from: Date; to: Date } | undefined {
  const from = toDate(hit.firstSeen)
  const to = toDate(hit.lastSeen)
  return hit.count > 1 && from && to && from < to ? { from, to } : undefined
}

export function occurrenceText(hit: ObservationHit): string {
  const span = occurrenceSpan(hit)
  if (span) return formatDateTimeRange(span.from, span.to)
  const at = toDate(hit.lastSeen)
  return at ? formatDateTime(at) : ''
}

/** 摘录由相邻的内容块拼成，Hub 用 ⏎ 分隔；界面上换成间隔号。 */
export function excerptText(excerpt: string): string {
  return excerpt.replaceAll(' ⏎ ', ' · ')
}

/** 关键词按空白拆开，每个词在摘录里分别标出。 */
export function keywordList(keywords: string): string[] {
  return keywords.split(/\s+/).filter((word) => word !== '')
}

/** 这一条有哪些需要用户知道的情况：没有文字的原因、脱敏、截断。 */
export function recordNotes(detail: ObservationDetail): string[] {
  const notes: string[] = []
  if (detail.blocks.length === 0) notes.push(missingTextReason(detail.scope, detail.ocrState))
  if (detail.redactionCount > 0) notes.push(t('保存之前已经隐去 {0} 处密码、密钥等凭据。', detail.redactionCount))
  if (detail.truncated) notes.push(t('文字超出了存储上限，后面的部分没有保存。'))
  return notes
}

function missingTextReason(scope: string, ocrState: string): string {
  if (scope === 'app') return t('这是一条应用切换记录：只记下了当时在前台的应用，没有屏幕文字。')
  if (ocrState.startsWith('skipped')) return t('这一次跳过了文字识别，没有保存屏幕文字。')
  if (ocrState === 'deferred') return t('文字识别推迟到了之后（省电或正在使用助手时）。画面还在原始缓冲里，稍后会补上文字。')
  if (ocrState === 'failed:frame-expired') return t('推迟的文字识别没能补上：原始画面已超过保留期限。')
  if (ocrState === 'failed' || ocrState.startsWith('failed:')) return t('这一次文字识别失败，没有保存屏幕文字。')
  return t('这一次的画面里没有识别出文字。')
}

/** 技术细节里最多列出多少个内容块的标识。 */
const LISTED_BLOCKS = 40

/** 技术细节。值是存储里的原始写法（状态名、标识），不翻译：反馈问题时要能原样对上。 */
export function technicalFacts(detail: ObservationDetail): { label: string; value: string }[] {
  const facts = [
    { label: t('记录标识'), value: detail.id },
    { label: t('采集批次'), value: detail.captureId },
    { label: t('触发方式'), value: detail.triggerKind },
    { label: t('范围'), value: detail.scope + (detail.focused ? ' · focused' : '') },
    { label: t('文字识别'), value: detail.ocrState },
    { label: t('辅助功能'), value: detail.axState + (detail.axTruncated ? ' · truncated' : '') },
    { label: t('脱敏规则版本'), value: String(detail.redactionVersion) },
  ]
  if (detail.blocks.length > 0) {
    const ids = detail.blocks.slice(0, LISTED_BLOCKS).map((block) => block.id)
    facts.push({ label: t('内容块标识'), value: ids.join(', ') + (detail.blocks.length > LISTED_BLOCKS ? ' …' : '') })
  }
  if (detail.frame) {
    const [x, y, width, height] = [detail.frame.x, detail.frame.y, detail.frame.width, detail.frame.height].map(Math.trunc)
    facts.push({ label: t('窗口范围'), value: `${x}, ${y} · ${width}×${height}` })
  }
  return facts
}
