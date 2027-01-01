/**
 * 界面文字。以中文原文为键：`t('已显示全部 {0} 条结果', count)`。
 *
 * 译文来自两处：从 Localizable.xcstrings 导出的 `locales/{语言}.json`（scripts/export-ui-strings.mjs），与界面自己新增的
 * `locales/ui/*.json`。Windows 上说法不同的（文件资源管理器、这台电脑、Ctrl……）由 `locales/windows.json` 覆盖，英文里随数量
 * 变的词由 `locales/plural.json` 给出：`{0} {0:file|files}`，参数是 1 时用前一个，其余用后一个。
 *
 * 切换语言立即生效：`setLocale` 换掉文字后通知订阅者，根组件重新渲染整棵树。用了 `memo` 的组件不会随根组件重新渲染，
 * 需要自己调用 `useLocale()`。
 */
import { useSyncExternalStore } from 'react'
import type zhHans from '@/locales/zh-Hans.json'
import type activity from '@/locales/ui/activity.json'
import type assistant from '@/locales/ui/assistant.json'
import type common from '@/locales/ui/common.json'
import type devices from '@/locales/ui/devices.json'
import type main from '@/locales/ui/main.json'
import type memories from '@/locales/ui/memories.json'
import type models from '@/locales/ui/models.json'
import type onboarding from '@/locales/ui/onboarding.json'
import type people from '@/locales/ui/people.json'
import type screen from '@/locales/ui/screen.json'
import type settings from '@/locales/ui/settings.json'
import { platform } from './platform'

export type Locale = 'zh-Hans' | 'en' | 'ja'
export const LOCALES: readonly Locale[] = ['zh-Hans', 'en', 'ja']

type Supplements = typeof activity &
  typeof assistant &
  typeof common &
  typeof devices &
  typeof main &
  typeof memories &
  typeof models &
  typeof onboarding &
  typeof people &
  typeof screen &
  typeof settings

/** 全部可用的键。写错一个字就通不过类型检查。 */
export type MessageKey = keyof typeof zhHans | keyof Supplements

export type MessageArgument = string | number | bigint

type ArgumentCount<Key extends string> = Key extends `${string}{3}${string}`
  ? [MessageArgument, MessageArgument, MessageArgument, MessageArgument]
  : Key extends `${string}{2}${string}`
    ? [MessageArgument, MessageArgument, MessageArgument]
    : Key extends `${string}{1}${string}`
      ? [MessageArgument, MessageArgument]
      : Key extends `${string}{0}${string}`
        ? [MessageArgument]
        : []

type Messages = Record<string, string>
type SupplementCatalog = Record<string, { en: string; ja: string }>
type PlatformCatalog = Record<string, Record<Locale, string>>

const catalogs: Record<Locale, () => Promise<{ default: Messages }>> = {
  'zh-Hans': () => import('@/locales/zh-Hans.json'),
  en: () => import('@/locales/en.json'),
  ja: () => import('@/locales/ja.json'),
}
const supplements = import.meta.glob<SupplementCatalog>('../locales/ui/*.json', { eager: true, import: 'default' })

interface State {
  locale: Locale
  formatLocale: string
  messages: Messages
  number: Intl.NumberFormat
}

let state: State = { locale: 'zh-Hans', formatLocale: 'zh-Hans', messages: {}, number: new Intl.NumberFormat('zh-Hans') }
const listeners = new Set<() => void>()

/**
 * 换成另一种语言。读到译文之后才生效，期间界面保持原来的语言。
 *
 * `formatLocale` 是写日期与数字用的标签：同一种语言，加上系统的地区与时制（`en-GB-u-ca-gregory-hc-h23`）。没有时按语言的习惯。
 */
export async function setLocale(locale: Locale, formatLocale: string = locale): Promise<void> {
  const messages = await loadMessages(locale)
  state = { locale, formatLocale, messages, number: new Intl.NumberFormat(formatLocale) }
  document.documentElement.lang = locale
  for (const listener of listeners) listener()
}

async function loadMessages(locale: Locale): Promise<Messages> {
  const messages: Messages = { ...(await catalogs[locale]()).default }
  if (locale !== 'zh-Hans') {
    for (const catalog of Object.values(supplements)) {
      for (const [key, translations] of Object.entries(catalog)) messages[key] = translations[locale]
    }
  }
  if (locale === 'en') Object.assign(messages, (await import('@/locales/plural.json')).default)
  if (platform() === 'windows') {
    const overrides = (await import('@/locales/windows.json')).default as PlatformCatalog
    for (const [key, texts] of Object.entries(overrides)) messages[key] = texts[locale]
  }
  return messages
}

export function locale(): Locale {
  return state.locale
}

/** 给 `Intl` 用的标签：日期、时刻与数字跟随系统的地区与时制。 */
export function formatLocale(): string {
  return state.formatLocale
}

/** 当前语言；语言变化时重新渲染调用它的组件。 */
export function useLocale(): Locale {
  return useSyncExternalStore(subscribe, locale)
}

function subscribe(listener: () => void): () => void {
  listeners.add(listener)
  return () => listeners.delete(listener)
}

/** 取一条文字。数字分组（1,234）；标识、年份这类不该分组的先转成字符串。 */
export function t<Key extends MessageKey>(key: Key, ...values: ArgumentCount<Key>): string {
  const text = state.messages[key] ?? key
  if (values.length === 0) return text
  return text.replace(/\{(\d)(?::([^|}]*)\|([^}]*))?\}/g, (placeholder, index: string, one?: string, many?: string) => {
    const value = (values as MessageArgument[])[Number(index)]
    if (value === undefined) return placeholder
    if (one !== undefined && many !== undefined) return String(value) === '1' ? one : many
    return typeof value === 'string' ? value : state.number.format(value)
  })
}

/** 系统或设置给出的语言标签（"ja-JP"、"zh-Hant-TW"）对应的界面语言。认不出的用英文。 */
export function matchLocale(tag: string): Locale {
  const language = tag.toLowerCase()
  if (language.startsWith('zh')) return 'zh-Hans'
  if (language.startsWith('ja')) return 'ja'
  return 'en'
}
