import { describe, expect, test } from 'vitest'
import en from '@/locales/en.json'
import ja from '@/locales/ja.json'
import plural from '@/locales/plural.json'
import windows from '@/locales/windows.json'
import zhHans from '@/locales/zh-Hans.json'
import { LOCALES, locale, matchLocale, setLocale, t, type MessageKey } from './i18n'
import { setPlatform } from './platform'

const supplements = import.meta.glob<Record<string, Record<string, string>>>('../locales/ui/*.json', { eager: true, import: 'default' })

/** 每一条文字：键、语言、译文，以及它来自哪里。 */
function* everyText(): Generator<{ key: string; locale: string; text: string; from: string }> {
  for (const [name, catalog] of [['zh-Hans', zhHans], ['en', en], ['ja', ja]] as const) {
    for (const [key, text] of Object.entries(catalog)) yield { key, locale: name, text, from: `${name}.json` }
  }
  for (const [from, catalog] of [...Object.entries(supplements), ['windows.json', windows] as const]) {
    for (const [key, texts] of Object.entries(catalog)) {
      for (const [name, text] of Object.entries(texts)) yield { key, locale: name, text, from }
    }
  }
  for (const [key, text] of Object.entries(plural)) yield { key, locale: 'en', text, from: 'plural.json' }
}

const argumentsOf = (text: string) => [...new Set([...text.matchAll(/\{(\d+)\}/g)].map((match) => match[1]))].sort().join()

// 导出的译文是否最新由 `npm test` 先用 export-ui-strings.mjs --check 核对。
describe('catalogs', () => {
  test('every interface string has all three languages', () => {
    expect(Object.keys(en)).toEqual(Object.keys(zhHans))
    expect(Object.keys(ja)).toEqual(Object.keys(zhHans))
    for (const [file, catalog] of Object.entries(supplements)) {
      for (const [key, texts] of Object.entries(catalog)) expect(Object.keys(texts).sort(), `${file}: ${key}`).toEqual(['en', 'ja'])
    }
    for (const [key, texts] of Object.entries(windows)) expect(Object.keys(texts).sort(), key).toEqual(['en', 'ja', 'zh-Hans'])
    expect([...everyText()].filter(({ text }) => text.trim() === '')).toEqual([])
  })

  test('translations keep the arguments of the source', () => {
    expect([...everyText()].filter(({ key, text }) => argumentsOf(key) !== argumentsOf(text))).toEqual([])
  })

  test('Japanese contains no Simplified Chinese characters', () => {
    // 只在简体中文里使用、日文写法不同的常用字（日文分别写作 們 這 説 時 間 記 憶 録 為 …）。
    const simplifiedOnly = /[们这说时间记忆录为没还从让给发现关开据处条键请输选择应显载档块获该结确认删设动务线统级网读页]/
    expect([...everyText()].filter((entry) => entry.locale === 'ja' && simplifiedOnly.test(entry.text))).toEqual([])
  })

  test('English sentences are separated by a space', () => {
    expect([...everyText()].filter((entry) => entry.locale === 'en' && /[.!?]\{\d\}/.test(entry.text))).toEqual([])
  })

  test('strings added here do not repeat the exported ones', () => {
    const seen = new Set(Object.keys(zhHans))
    for (const [file, catalog] of Object.entries(supplements)) {
      for (const key of Object.keys(catalog)) {
        expect(seen.has(key), `${file}: ${key}`).toBe(false)
        seen.add(key)
      }
    }
  })
})

describe('wording on Windows', () => {
  /** 只属于 macOS 的说法。 */
  const macOnly = /\bMacs?\b|macOS|访达|Finder|菜单栏|[Mm]enu bar|メニューバー|系统设置|System Settings|システム設定|钥匙串|[Kk]eychain|キーチェーン|Homebrew|⌘|⌥|⇧|⌃|\bDock\b/
  /** 只在 macOS 上出现的内容：屏幕录制权限，与 v0.2 的旧数据。 */
  const neverShownOnWindows = [
    '点「授权」后，在系统设置的「屏幕与系统音频录制」里打开 Amai 的开关，再回到这里。系统可能提示需要重新打开 Amai，可以选择「稍后」，完成设置时 Amai 会自动重新启动。',
    'Amai 需要屏幕录制权限才能看到屏幕上的内容。两项权限都可以随时在系统设置中撤销。',
    '需要屏幕录制权限才能记录。在系统设置中允许后，需要重新启动 Amai 才会生效',
    '这台 Mac 上有 Amai v0.2 的记忆还没有迁移。这个版本不再包含迁移工具：请先安装 Amai v0.3，打开它完成迁移，然后再升级到这个版本。你的数据没有任何改动。',
  ]

  test('everything that names a part of macOS has a Windows wording', () => {
    const missing = new Set<string>()
    for (const { key, text, from } of everyText()) {
      if (from !== 'windows.json' && macOnly.test(text) && !(key in windows) && !neverShownOnWindows.includes(key)) missing.add(key)
    }
    expect([...missing]).toEqual([])
  })

  test('the Windows wording itself does not mention macOS', () => {
    // 说的是另一台设备时可以提到 Mac。
    const aboutAnotherDevice = /另一台|其他|[Aa]nother|other|ほか|別の/
    expect(Object.entries(windows).filter(([, texts]) => Object.values(texts).some((text) => macOnly.test(text) && !aboutAnotherDevice.test(text)))).toEqual([])
  })

  test('overrides refer to existing strings', () => {
    const keys = new Set([...Object.keys(zhHans), ...Object.values(supplements).flatMap((catalog) => Object.keys(catalog))])
    expect(Object.keys(windows).filter((key) => !keys.has(key))).toEqual([])
  })

  test('is used only on Windows', async () => {
    const key = '在访达中显示'
    expect(t(key)).toBe('在访达中显示')
    setPlatform('windows')
    await setLocale('zh-Hans')
    expect(t(key)).toBe(windows[key]['zh-Hans'])
    expect(t(key)).not.toContain('访达')
  })
})

describe('t', () => {
  test('uses the current language and falls back to the source', async () => {
    expect(t('屏幕记录')).toBe('屏幕记录')
    await setLocale('en')
    expect(t('屏幕记录')).toBe('Screen History')
    expect(document.documentElement.lang).toBe('en')
    await setLocale('ja')
    expect(locale()).toBe('ja')
    expect(t('屏幕记录')).toBe(ja['屏幕记录'])
  })

  test('fills in arguments in any order and groups numbers', async () => {
    expect(t('已显示全部 {0} 条结果', 12345)).toBe('已显示全部 12,345 条结果')
    expect(t('已显示全部 {0} 条结果', '12345')).toBe('已显示全部 12345 条结果')
    // 参数里的花括号不会被当成占位符再替换一次。
    expect(t('{0} 小时 {1} 分', '{1}', 5)).toBe('{1} 小时 5 分')
  })

  test('English follows the number', async () => {
    await setLocale('en')
    const written = (key: string, count: number) => (t as (key: MessageKey, ...counts: number[]) => string)(key as MessageKey, count, count, count)
    for (const key of Object.keys(plural)) {
      // 多于一个时就是导出的那一句。
      expect(written(key, 5)).toBe(en[key as keyof typeof en].replace(/\{\d\}/g, '5'))
      expect(written(key, 0)).toBe(written(key, 5).replaceAll('5', '0'))
      expect(written(key, 1)).not.toBe(written(key, 5).replaceAll('5', '1'))
    }
    expect(t('已删除 {0} 条屏幕记录，以及 {1} 个不再被引用的内容块。', 1, 3)).toBe('Deleted 1 screen record and 3 text blocks that were no longer referenced.')
    expect(t('新写入或更新 {0} 个文件，{1} 个文件内容没有变化。', 1, 1)).toBe('Wrote or updated 1 file; 1 file was unchanged.')
    // 已经写成文字的数也一样。
    expect(t('记录 {0} 条 · 文字 {1} 份', '1', '1,234')).toBe('1 record · 1,234 unique texts')
  })

  test('applies a language only after its strings have loaded', async () => {
    const pending = setLocale('en')
    expect(locale()).toBe('zh-Hans')
    await pending
    expect(locale()).toBe('en')
  })
})

test('language tags map to the supported languages', () => {
  expect(LOCALES).toEqual(['zh-Hans', 'en', 'ja'])
  expect(['ja', 'ja-JP', 'ja_JP'].map(matchLocale)).toEqual(['ja', 'ja', 'ja'])
  expect(['zh-Hans', 'zh-Hans-JP', 'zh-CN'].map(matchLocale)).toEqual(['zh-Hans', 'zh-Hans', 'zh-Hans'])
  expect(['en', 'en-GB', 'fr-FR', ''].map(matchLocale)).toEqual(['en', 'en', 'en', 'en'])
})
