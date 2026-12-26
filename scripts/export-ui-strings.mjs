#!/usr/bin/env node
//
// 把界面文字的译文导出给共享界面（src/node/ui）：每种语言一份 JSON，放在 src/node/ui/src/locales。
//
// 译文的唯一来源是 src/node/macos/Resources/Localizable.xcstrings（docs/node-architecture.md §4.4）；导出的文件不要手改，
// 改了来源之后重新运行。界面自己新增的文字不在这里，见 src/node/ui/README.md「文字」。
//
// 隐私等级的例子也从这里导出（privacy-topics.json）：分类用的提示词、macOS 版与这个界面用同一份表
//（src/hub/testdata/spec/privacy/strings.json），说法必须一致。
//
//   scripts/export-ui-strings.mjs            写出这些 JSON
//   scripts/export-ui-strings.mjs --check    只核对已提交的是否最新，过期时以非零状态退出
//
// 键是中文原文。占位符换成从 0 开始的编号参数（"%lld 条记忆 · 最近 %@" → "{0} 条记忆 · 最近 {1}"）：译文里的语序可以不同，
// 数字与文字也不用再区分写法。
//
import { readFileSync, writeFileSync } from 'node:fs'
import { join, relative } from 'node:path'
import { fileURLToPath } from 'node:url'

const root = fileURLToPath(new URL('..', import.meta.url))
const source = join(root, 'src/node/macos/Resources/Localizable.xcstrings')
const privacySpec = join(root, 'src/hub/testdata/spec/privacy/strings.json')
const target = join(root, 'src/node/ui/src/locales')
const locales = ['zh-Hans', 'en', 'ja']

const PLACEHOLDER = /%(?:(\d+)\$)?(@|l{0,2}[dux]|\.?\d*l?f|%)/g

/** 把一条文字里的占位符换成编号参数。认不出的写法直接报错：留着会原样显示在界面上。 */
function numbered(text, where) {
  if (/[{}]/.test(text)) throw new Error(`${where}: braces are reserved for arguments: ${text}`)
  let next = 0
  const converted = text.replace(PLACEHOLDER, (_, position, kind) => {
    if (kind === '%') return '%'
    return `{${position ? Number(position) - 1 : next++}}`
  })
  // 剩下的百分号只能是文字里的（"50%"），后面不会跟着格式字符。
  const leftover = text.replace(PLACEHOLDER, '').match(/%[a-zA-Z@\d]/)
  if (leftover) throw new Error(`${where}: unknown placeholder ${leftover[0]} in: ${text}`)
  return converted
}

function argumentsOf(text) {
  return [...new Set([...text.matchAll(/\{(\d+)\}/g)].map((match) => match[1]))].sort().join()
}

function exportCatalogs() {
  const { strings, sourceLanguage } = JSON.parse(readFileSync(source, 'utf8'))
  if (sourceLanguage !== 'zh-Hans') throw new Error(`unexpected source language ${sourceLanguage}`)
  const catalogs = Object.fromEntries(locales.map((locale) => [locale, {}]))
  for (const original of Object.keys(strings).sort()) {
    if (original === '') continue
    const entry = strings[original]
    const key = numbered(original, 'source')
    if (key in catalogs['zh-Hans']) throw new Error(`two source strings become the same key: ${key}`)
    for (const locale of locales) {
      const unit = entry.localizations?.[locale]?.stringUnit
      let text = unit?.value
      if (text === undefined) {
        // 源语言没有单独的写法时就是键本身；标为不翻译的（专有名称）三种语言相同。
        if (locale !== 'zh-Hans' && entry.shouldTranslate !== false) throw new Error(`${locale}: missing translation of: ${original}`)
        text = original
      }
      const converted = numbered(text, locale)
      if (argumentsOf(converted) !== argumentsOf(key)) throw new Error(`${locale}: arguments differ from the source: ${original}`)
      catalogs[locale][key] = converted
    }
  }
  return catalogs
}

/** 每个主题四个例子，依次是 L0–L3。 */
function exportPrivacyTopics() {
  const { examples } = JSON.parse(readFileSync(privacySpec, 'utf8'))
  return Object.fromEntries(
    Object.entries(examples).map(([topic, levels]) => [topic, levels.map(({ zh, en, ja }) => ({ 'zh-Hans': zh, en, ja }))]),
  )
}

const check = process.argv.includes('--check')
let stale = false
const files = { ...exportCatalogs(), 'privacy-topics': exportPrivacyTopics() }
for (const [name, catalog] of Object.entries(files)) {
  const file = join(target, `${name}.json`)
  const content = `${JSON.stringify(catalog, null, 1)}\n`
  if (check) {
    let current = ''
    try {
      current = readFileSync(file, 'utf8')
    } catch {
      // 文件不存在就是过期。
    }
    if (current !== content) {
      stale = true
      console.error(`${relative(root, file)} is out of date; run scripts/export-ui-strings.mjs`)
    }
  } else {
    writeFileSync(file, content)
    console.log(`${relative(root, file)}: ${Object.keys(catalog).length} entries`)
  }
}
if (stale) process.exit(1)
