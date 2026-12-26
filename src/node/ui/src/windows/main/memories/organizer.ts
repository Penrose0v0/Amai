/**
 * 把一个分类的记忆排成小节、项目与财务的两种条目。
 *
 * 只用数据里已有的字段（分类、小节、时间、结构化字段），不调用模型，也不从文字里猜：工作按项目，是因为它的小节名就是项目名；
 * 社交按人物，由 Hub 给出谁关联了哪条记忆。条目开头的〔决策〕只单独排版，不据此分组。
 */
import { timestampMs } from '@bufbuild/protobuf/wkt'
import {
  Activity as Waveform,
  ArrowDownLeft,
  ArrowUpRight,
  Banknote,
  Briefcase,
  BriefcaseMedical,
  Calendar,
  CircleCheck,
  Dumbbell,
  Flag,
  GraduationCap,
  Heart,
  IdCard,
  Landmark,
  MessagesSquare,
  SlidersHorizontal,
  Sparkle,
  Split,
  Stethoscope,
  Target,
  TrendingUp,
  Users,
  type LucideIcon,
} from 'lucide-react'
import type { MemoryRecord } from '@/gen/amai/v1/records_pb'
import { parseDay } from '@/lib/format'
import { LOCALES, locale, type Locale } from '@/lib/i18n'

/** 页面顶部的分类，按给人看的顺序（授权的那张列表另有顺序）。 */
export const CATEGORIES = ['general', 'work', 'social', 'goals', 'health', 'finance'] as const
export type MemoryCategory = (typeof CATEGORIES)[number]

export function isCategory(value: string | undefined): value is MemoryCategory {
  return CATEGORIES.some((category) => category === value)
}

// 小节

interface KnownSection {
  key: string
  /** 记忆生成写进数据里的名称，与 `LOCALES` 的顺序相同。它既用来认出小节，也是标题的译文，所以不在语言文件里。 */
  names: readonly [zhHans: string, en: string, ja: string]
  /** 只帮助扫读，不表示状态。 */
  icon?: LucideIcon
}

/** 各个分类的推荐小节，按推荐的顺序。工作按项目分，没有推荐小节。 */
const KNOWN_SECTIONS: Partial<Record<string, readonly KnownSection[]>> = {
  general: [
    { key: 'basics', names: ['基本信息', 'Basic information', '基本情報'], icon: IdCard },
    { key: 'education', names: ['教育背景', 'Education', '学歴'], icon: GraduationCap },
    { key: 'preferences', names: ['个人偏好', 'Preferences', '好み'], icon: SlidersHorizontal },
    { key: 'status', names: ['当前状态', 'Current status', '現在の状況'], icon: Sparkle },
    { key: 'work', names: ['工作概况', 'Work overview', '仕事の概要'], icon: Briefcase },
    { key: 'health', names: ['健康概况', 'Health overview', '健康の概要'], icon: Heart },
    { key: 'finance', names: ['财务概况', 'Finance overview', '財務の概要'], icon: Banknote },
    { key: 'goals', names: ['目标概况', 'Goals overview', '目標の概要'], icon: Target },
    { key: 'relationships', names: ['重要关系', 'Key relationships', '大切な人間関係'], icon: Users },
    { key: 'other', names: ['其他', 'Other', 'その他'] },
  ],
  goals: [
    { key: 'long-term', names: ['长期目标', 'Long-term goals', '長期目標'], icon: Flag },
    { key: 'plans', names: ['计划', 'Plans', '計画'], icon: Calendar },
    { key: 'done', names: ['已完成', 'Completed', '達成済み'], icon: CircleCheck },
    { key: 'decisions', names: ['决策', 'Decisions', '決定'], icon: Split },
  ],
  social: [
    { key: 'relationships', names: ['关系', 'Relationships', '人間関係'], icon: Users },
    { key: 'conversations', names: ['重要交流', 'Key conversations', '重要なやりとり'], icon: MessagesSquare },
    { key: 'commitments', names: ['约定', 'Commitments', '約束'], icon: Calendar },
  ],
  health: [
    { key: 'metrics', names: ['基本指标', 'Basic metrics', '基本指標'], icon: Waveform },
    { key: 'concerns', names: ['健康关注', 'Health concerns', '気になること'], icon: Stethoscope },
    { key: 'exercise-diet', names: ['运动与饮食', 'Exercise and diet', '運動と食事'], icon: Dumbbell },
    { key: 'changes', names: ['重要变化', 'Notable changes', '大きな変化'], icon: ArrowUpRight },
    { key: 'diagnoses', names: ['医学诊断', 'Medical diagnoses', '医師の診断'], icon: BriefcaseMedical },
  ],
  finance: [
    { key: 'income', names: ['收入', 'Income', '収入'], icon: ArrowDownLeft },
    { key: 'expenses', names: ['支出', 'Expenses', '支出'], icon: ArrowUpRight },
    { key: 'assets', names: ['资产', 'Assets', '資産'], icon: Landmark },
    { key: 'investments', names: ['投资', 'Investments', '投資'], icon: TrendingUp },
    { key: 'decisions', names: ['财务决策', 'Financial decisions', 'お金の決定'], icon: Split },
  ],
}

function knownSection(category: string, name: string | undefined): KnownSection | undefined {
  return name ? KNOWN_SECTIONS[category]?.find((section) => section.names.includes(name)) : undefined
}

const nameIn = (section: KnownSection, language: Locale): string => section.names[LOCALES.indexOf(language)] ?? section.names[0]

/** 小节的名称：推荐小节用界面语言，其余照数据里的写法。不属于任何小节时为空。 */
export function sectionName({ category, section }: Pick<MemoryRecord, 'category' | 'section'>, language = locale()): string | undefined {
  const known = knownSection(category, section)
  return known ? nameIn(known, language) : section || undefined
}

/** 推荐小节的图标；自定义的小节与项目没有。 */
export function sectionIcon(category: string, key: string | undefined): LucideIcon | undefined {
  return KNOWN_SECTIONS[category]?.find((section) => section.key === key)?.icon
}

export interface MemoryGroup {
  /** 在一页里唯一，也作折叠状态的键。 */
  id: string
  /** 推荐小节的键。 */
  key?: string
  /** 不属于任何小节的那一组没有标题。 */
  title?: string
  memories: readonly MemoryRecord[]
}

const updatedAt = (memory: MemoryRecord): number => (memory.updateTime ? timestampMs(memory.updateTime) : 0)

function grouped(memories: readonly MemoryRecord[], describe: (memory: MemoryRecord) => Omit<MemoryGroup, 'memories'>): MemoryGroup[] {
  const groups = new Map<string, MemoryGroup & { memories: MemoryRecord[] }>()
  for (const memory of memories) {
    const group = describe(memory)
    const found = groups.get(group.id)
    if (found) found.memories.push(memory)
    else groups.set(group.id, { ...group, memories: [memory] })
  }
  return [...groups.values()]
}

/**
 * 按小节：推荐小节在前、按推荐的顺序，其余按出现的先后，不属于任何小节的在最后；小节里保持原来的顺序。
 * 同一个推荐小节在数据里有几种语言的写法时并成一组。
 */
export function sections(memories: readonly MemoryRecord[], category: string, language = locale()): MemoryGroup[] {
  const order = KNOWN_SECTIONS[category] ?? []
  const rank = ({ id, key }: MemoryGroup) => {
    if (id === 'none') return order.length + 1
    const index = order.findIndex((section) => section.key === key)
    return index < 0 ? order.length : index
  }
  return grouped(memories, ({ section }) => {
    const known = knownSection(category, section)
    if (known) return { id: `known:${known.key}`, key: known.key, title: nameIn(known, language) }
    return section ? { id: `custom:${section}`, title: section } : { id: 'none' }
  }).sort((a, b) => rank(a) - rank(b))
}

/** 工作：按项目。最近有变化的项目在前，项目里新的在前；没有归入项目的在最后。 */
export function projects(memories: readonly MemoryRecord[]): MemoryGroup[] {
  const latest = (group: MemoryGroup) => Math.max(...group.memories.map(updatedAt))
  return grouped(memories, ({ section }) => (section ? { id: `project:${section}`, title: section } : { id: 'none' }))
    .map((group) => ({ ...group, memories: group.memories.toSorted((a, b) => updatedAt(b) - updatedAt(a) || a.position - b.position) }))
    .sort((a, b) => Number(!a.title) - Number(!b.title) || latest(b) - latest(a))
}

/** 综合里的"工作概况"这类小节是对另一个分类的概括：给一个去那里的入口。 */
export function overviewTarget(generalSection: string | undefined): MemoryCategory | undefined {
  switch (generalSection) {
    case 'work':
    case 'health':
    case 'finance':
    case 'goals':
      return generalSection
    case 'relationships':
      return 'social'
    default:
      return undefined
  }
}

/** 一组记忆排成卡片大约有多高，单位任意：只用来把卡片分到两栏里。中日文一个字的宽度大约是拉丁字母的两倍。 */
export function weight(memories: readonly MemoryRecord[], charactersPerLine = 26): number {
  return memories.reduce((total, { text }) => {
    const width = Array.from(text).reduce((sum, character) => sum + (character.codePointAt(0)! > 0x2e7f ? 1 : 0.5), 0)
    return total + 0.6 + Math.ceil(width / charactersPerLine)
  }, 2)
}

/** 搜索结果按分类：当前分类在最前，其余按页面顶部的顺序；组内保持相关度的顺序。认不出的分类排在最后，一条都不丢。 */
export function searchGroups(memories: readonly MemoryRecord[], current: string): { category: string; memories: readonly MemoryRecord[] }[] {
  const order = [current, ...CATEGORIES.filter((category) => category !== current)]
  const rank = (category: string) => (order.includes(category) ? order.indexOf(category) : order.length)
  return grouped(memories, ({ category }) => ({ id: category }))
    .map((group) => ({ category: group.id, memories: group.memories }))
    .sort((a, b) => rank(a.category) - rank(b.category) || a.category.localeCompare(b.category))
}

/** 一条记忆说的是哪一天：最近的来源日期；没有来源日期时是它最近一次变化的那天。 */
export function memoryDay(memory: MemoryRecord): Date {
  const latest = memory.sourceDays.reduce<string>((max, day) => (day > max ? day : max), '')
  return parseDay(latest) ?? new Date(updatedAt(memory))
}

export function lastChanged(memory: MemoryRecord): Date {
  return new Date(updatedAt(memory))
}

// 条目的文字

/**
 * 写在开头的标签（〔决策〕、[Open]）与其余的正文。只认开头的一对括号，不超过 12 个字，免得把句子里普通的括号当成标签。
 */
export function leadingTag(text: string): { tag?: string; body: string } {
  const match = /^\s*(?:〔([^〕\n]+)〕|\[([^\]\n]+)\]|【([^】\n]+)】)\s*(\S[\s\S]*)$/.exec(text)
  const tag = match?.[1] ?? match?.[2] ?? match?.[3]
  if (!match || !tag || Array.from(tag).length > 12) return { body: text }
  return { tag, body: match[4]!.trimEnd() }
}

export interface Amount {
  /** 能当成数字的加了千位分隔。 */
  amount: string
  currency?: string
  /** yyyy-MM-dd */
  date?: string
  /** 日期是截至日（余额、资产），不是交易日。 */
  isAsOf: boolean
}

/** 财务条目的金额、币种与日期。没有金额时为空。 */
export function amountOf({ attributes }: Pick<MemoryRecord, 'attributes'>): Amount | undefined {
  const raw = attributes['amount']?.trim()
  if (!raw) return undefined
  const date = attributes['asof'] || attributes['txn']
  const currency = currencyOf(attributes)
  return { amount: groupThousands(raw), ...(currency ? { currency } : {}), ...(date ? { date } : {}), isAsOf: Boolean(attributes['asof']) }
}

const currencyOf = (attributes: MemoryRecord['attributes']) => attributes['cur'] ?? attributes['currency']

/** 只处理写法规整的数字；"约 3 万""12.50"原样显示，不替用户改写。 */
function groupThousands(raw: string): string {
  const match = /^(-?)(0|[1-9]\d*)(\.\d*[1-9])?$/.exec(raw)
  if (!match) return raw
  return `${match[1]}${match[2]!.replace(/\B(?=(\d{3})+$)/g, ',')}${match[3] ?? ''}`
}

/**
 * 列表里显示的正文。写入财务条目时会在末尾补上"（截至 日期）〔金额 币种〕"，保证原文里看得到日期与币种；列表按结构化字段
 * 显示它们，这里就不再重复。只去掉与字段逐字相同的标注，写在句子里的日期与金额不动；详情里仍是完整的原文。
 */
export function listText({ text, attributes }: Pick<MemoryRecord, 'text' | 'attributes'>): string {
  const amount = attributes['amount']
  if (amount === undefined) return text
  let shown = text.trim()
  const dropSuffix = (suffix: string): boolean => {
    if (!shown.endsWith(suffix) || shown === suffix) return false
    shown = shown.slice(0, -suffix.length).trimEnd()
    return true
  }
  const currency = currencyOf(attributes)
  if (currency !== undefined) dropSuffix(`〔${amount} ${currency}〕`)
  const date = attributes['asof'] ?? attributes['txn']
  if (date) {
    // 三种记忆语言各自的写法，见 src/hub/internal/memorygen/writer_memories.go 的 financeEntry。
    const annotations = [`（截至 ${date}）`, `(as of ${date})`, `（${date} 時点）`, `（交易日 ${date}）`, `(transaction date ${date})`, `（取引日 ${date}）`]
    annotations.some(dropSuffix)
  }
  return shown
}

/**
 * 财务条目在列表里怎么显示。同一个日期、同一笔金额只出现一次，而且不改写句子：句子里已经写着金额的，把那一处加重；
 * 没有写的，才由结构化字段补在旁边。
 */
export interface FinanceDisplay {
  amount: Amount
  /** 去掉标注与开头的标签之后的正文。 */
  text: string
  /** 正文里写着这笔金额的位置：[起, 止)。 */
  amountRange?: readonly [number, number]
  /** 正文里没有写这个日期，要单独列出。 */
  showsDate: boolean
}

export function financeDisplay(memory: Pick<MemoryRecord, 'text' | 'attributes'>): FinanceDisplay | undefined {
  const amount = amountOf(memory)
  if (!amount) return undefined
  const text = leadingTag(listText(memory)).body
  const amountRange = numberRange(amount.amount, text) ?? numberRange(memory.attributes['amount']!.trim(), text)
  return { amount, text, ...(amountRange ? { amountRange } : {}), showsDate: amount.date !== undefined && !text.includes(amount.date) }
}

/** 紧挨着就说明是同一个数的一部分；"3万"里的 3 也不是一笔 3 元的金额。 */
const digit = /[\p{N}〇零一二三四五六七八九十百千万億亿兆]/u

/** 一个数在文字里作为完整的数出现的位置："1,204,300" 里的 204 不算。 */
export function numberRange(number: string, text: string): readonly [number, number] | undefined {
  if (number === '') return undefined
  for (let start = text.indexOf(number); start >= 0; start = text.indexOf(number, start + number.length)) {
    const end = start + number.length
    const before = text.charAt(start - 1)
    const [after, next] = [text.charAt(end), text.charAt(end + 1)]
    const joinedBefore = digit.test(before) || before === ',' || before === '.'
    const joinedAfter = digit.test(after) || ((after === ',' || after === '.') && digit.test(next))
    if (!joinedBefore && !joinedAfter) return [start, end]
  }
  return undefined
}

/** 有截至日的是"现在有多少"（余额、资产），其余的是一笔一笔的记录。 */
export function balances(memories: readonly MemoryRecord[]): { balances: MemoryRecord[]; entries: MemoryRecord[] } {
  const isBalance = (memory: MemoryRecord) => amountOf(memory)?.isAsOf === true
  return { balances: memories.filter(isBalance), entries: memories.filter((memory) => !isBalance(memory)) }
}
