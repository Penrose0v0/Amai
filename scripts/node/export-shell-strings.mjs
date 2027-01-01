#!/usr/bin/env node
//
// 把外壳（菜单、对话框、窗口标题）的文字导出成每种语言一份 JSON：src/node/app/strings/{zh-Hans,en,ja}.json。
//
//   scripts/node/export-shell-strings.mjs            写出
//   scripts/node/export-shell-strings.mjs --check    只核对已提交的是否最新，过期时以非零状态退出
//
// 清单在 src/node/app/strings/source.json。每一条是：
//   { "key": "<中文原文>" }                  取 Localizable.xcstrings 里的译文，与网页界面用同一份（docs/node-architecture.md §4.4）
//   { "zh-Hans": …, "en": …, "ja": … }       只有外壳用到、那份译文里没有的
//   另有 "windows" 的，是 Windows 上说法不同的三种语言。
// 占位符换成从 0 开始的编号参数（"%@" → "{0}"）。
//
import { readFileSync, writeFileSync } from 'node:fs'
import { dirname, join, relative } from 'node:path'
import { fileURLToPath } from 'node:url'

const root = join(dirname(fileURLToPath(import.meta.url)), '../..')
const catalog = JSON.parse(readFileSync(join(root, 'src/node/macos/Resources/Localizable.xcstrings'), 'utf8'))
const directory = join(root, 'src/node/app/strings')
const source = JSON.parse(readFileSync(join(directory, 'source.json'), 'utf8'))
const locales = ['zh-Hans', 'en', 'ja']

const PLACEHOLDER = /%(?:(\d+)\$)?(@|l{0,2}[dux]|%)/g

function numbered(text) {
  let next = 0
  return text.replace(PLACEHOLDER, (_, position, kind) => (kind === '%' ? '%' : `{${position ? Number(position) - 1 : next++}}`))
}

function fromCatalog(key, locale) {
  const entry = catalog.strings[key]
  if (!entry) throw new Error(`not in Localizable.xcstrings: ${key}`)
  const text = entry.localizations?.[locale]?.stringUnit?.value ?? (locale === 'zh-Hans' ? key : undefined)
  if (text === undefined) throw new Error(`${locale}: missing translation of: ${key}`)
  return numbered(text)
}

const placeholders = (text) => [...new Set(text.match(/\{\d\}/g))].sort().join()

function translate(id, entry) {
  const base = Object.fromEntries(locales.map((locale) => [locale, entry.key ? fromCatalog(entry.key, locale) : entry[locale]]))
  const variants = [base, ...(entry.windows ? [entry.windows] : [])]
  for (const texts of variants) {
    for (const locale of locales) {
      if (!texts[locale]) throw new Error(`${id}: no ${locale} text`)
      if (placeholders(texts[locale]) !== placeholders(base['zh-Hans'])) throw new Error(`${id}: arguments differ in ${locale}`)
    }
  }
  return base
}

let stale = false
const bases = Object.fromEntries(Object.entries(source).map(([id, entry]) => [id, translate(id, entry)]))
for (const locale of locales) {
  const strings = Object.fromEntries(Object.entries(bases).map(([id, texts]) => [id, texts[locale]]))
  const windows = Object.fromEntries(
    Object.entries(source).filter(([, entry]) => entry.windows).map(([id, entry]) => [id, entry.windows[locale]]),
  )
  const file = join(directory, `${locale}.json`)
  const content = `${JSON.stringify({ strings, windows }, null, 2)}\n`
  if (process.argv.includes('--check')) {
    let current = ''
    try {
      current = readFileSync(file, 'utf8')
    } catch {
      // 文件不存在就是过期。
    }
    if (current !== content) {
      stale = true
      console.error(`${relative(root, file)} is out of date; run scripts/node/export-shell-strings.mjs`)
    }
  } else {
    writeFileSync(file, content)
    console.log(`${relative(root, file)}: ${Object.keys(strings).length} strings`)
  }
}
if (stale) process.exit(1)
