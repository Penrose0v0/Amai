import type { Locale } from '@/lib/i18n'

/** 同一段文字的三种语言：简体中文、英文、日文。 */
export type Tri = readonly [zhHans: string, en: string, ja: string]
export type Text = string | Tri

/** 隐私等级 L0–L4；null 是还没有分类。 */
export type SeedLevel = 0 | 1 | 2 | 3 | 4 | null

const INDEX = { 'zh-Hans': 0, en: 1, ja: 2 } as const satisfies Record<Locale, number>

export function resolveText(text: Text, locale: Locale): string {
  return typeof text === 'string' ? text : text[INDEX[locale]]
}
