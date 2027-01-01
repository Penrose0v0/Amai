#!/usr/bin/env node
//
// 汇总随应用分发的第三方软件与它们的许可，写成一个文本文件，放进安装包。
//
//   scripts/node/third-party-licenses.mjs --target <Rust 目标三元组> --go <Go 程序> [--go …] --out <文件>
//
// 三个来源，都以这一次要分发的东西为准：
//   - Rust：amai-node-app 与 amai-mcp 在这个平台上的依赖（Cargo.lock 里的版本）。不含构建时与测试时的依赖，也不含过程宏：
//     它们不进入程序。
//   - Go：amai-hub 与 amai-agent 这些可执行文件自己记录的模块清单（`go version -m`）。
//   - npm：界面的生产依赖（package-lock.json 里没有标成 dev 的）。
//
// 有包声明的许可不在 ALLOWED 里、或者找不到许可文字又没有标准文字可用时，以非零状态退出：新的依赖带来新的条款时要有人看过，
// 不能悄悄发出去。
//
import { execFileSync } from 'node:child_process'
import { createHash } from 'node:crypto'
import { existsSync, readFileSync, readdirSync, statSync, writeFileSync } from 'node:fs'
import { basename, dirname, join } from 'node:path'
import { fileURLToPath } from 'node:url'
import { parseArgs } from 'node:util'

const root = join(dirname(fileURLToPath(import.meta.url)), '../..')
const { values: options } = parseArgs({
  options: { target: { type: 'string' }, go: { type: 'string', multiple: true }, out: { type: 'string' } },
})
if (!options.target || !options.go || !options.out) {
  console.error('usage: third-party-licenses.mjs --target <triple> --go <Go program> [--go …] --out <file>')
  process.exit(2)
}

// 只要求保留版权与许可文字的，以及只对自己那份源码要求公开的（MPL-2.0：我们没有改动，注明取得源码的地址即可）。CPL-1.0 只有 Windows
// 安装程序里 NSIS 的解压代码用到，作者另外允许与它链接的程序不受约束。
const ALLOWED = new Set([
  '0BSD', 'Apache-2.0', 'Apache-2.0 WITH LLVM-exception', 'BSD-2-Clause', 'BSD-3-Clause', 'BlueOak-1.0.0', 'CC0-1.0',
  'CPL-1.0 WITH LZMA-exception', 'IJG', 'ISC', 'MIT', 'MIT-0', 'MPL-2.0', 'Python-2.0', 'Unicode-3.0', 'Unlicense', 'Zlib',
])
const LICENSE_FILE = /^(licen[sc]e|copying|unlicense|notice|copyright)/i

const problems = []
const run = (command, args, cwd = root) =>
  execFileSync(command, args, { cwd, encoding: 'utf8', maxBuffer: 256 * 1024 * 1024, stdio: ['ignore', 'pipe', 'inherit'] })
const tidy = (text) => text.replace(/^\uFEFF/, '').replace(/\r\n?/g, '\n').replace(/[ \t]+$/gm, '').trim()

/** 一个目录里的许可文字；LICENSES/ 这样的子目录也看一层。 */
function textsIn(directory) {
  const texts = []
  for (const name of readdirSync(directory).filter((name) => LICENSE_FILE.test(name)).sort()) {
    const path = join(directory, name)
    if (statSync(path).isDirectory()) texts.push(...readdirSync(path).sort().map((file) => tidy(readFileSync(join(path, file), 'utf8'))))
    else if (!/\.(rs|go|js|html)$/.test(name)) texts.push(tidy(readFileSync(path, 'utf8')))
  }
  // 有的包把许可文件写成指向上级目录的一行路径（检出时的符号链接），那不是许可文字。
  return texts.filter((text) => text.length > 80)
}

/** SPDX 表达式里的每一项；老写法用 "/" 表示"或"。 */
const licensesIn = (expression) =>
  expression.replace(/[()]/g, ' ').split(/\s+(?:OR|AND)\s+|\s*\/\s*/).map((name) => name.trim()).filter(Boolean)

function rustPackages() {
  const metadata = JSON.parse(
    run('cargo', ['metadata', '--format-version', '1', '--locked', '--filter-platform', options.target], join(root, 'src/node')),
  )
  const packages = new Map(metadata.packages.map((entry) => [entry.id, entry]))
  const nodes = new Map(metadata.resolve.nodes.map((node) => [node.id, node]))
  const waiting = metadata.packages.filter(({ name }) => name === 'amai-node-app' || name === 'amai-mcp').map(({ id }) => id)
  const reached = new Set()
  while (waiting.length > 0) {
    const id = waiting.pop()
    if (reached.has(id) || packages.get(id).targets.some(({ kind }) => kind.includes('proc-macro'))) continue
    reached.add(id)
    for (const dependency of nodes.get(id).deps) {
      if (dependency.dep_kinds.some(({ kind }) => kind === null)) waiting.push(dependency.pkg)
    }
  }
  return [...reached].map((id) => packages.get(id)).filter(({ source }) => source).map((entry) => ({
    name: entry.name,
    version: entry.version,
    license: entry.license ?? '',
    from: entry.repository ?? `https://crates.io/crates/${entry.name}`,
    authors: entry.authors,
    texts: textsIn(dirname(entry.manifest_path)),
  }))
}

/** Go 的模块不声明 SPDX 标识，从许可文字认。模块自己的许可在 LICENSE 里，排在它附带的第三方许可前面，所以取第一个认得出的。 */
const recognize = (texts) => texts.map(recognizeText).find(Boolean) ?? ''

function recognizeText(text) {
  if (/Mozilla Public License,? (version|v\.) 2\.0/i.test(text)) return 'MPL-2.0'
  if (/Apache License\s+Version 2\.0/i.test(text)) return 'Apache-2.0'
  if (/Permission is hereby granted, free of charge/i.test(text)) return 'MIT'
  // 有两种通行的写法："and" 与 "and/or"。
  if (/Permission to use, copy, modify, and(\/or)? distribute/i.test(text)) return 'ISC'
  if (/Redistribution and use in source and binary forms/i.test(text)) {
    return /neither the name|names? of (its|the) contributors/i.test(text) ? 'BSD-3-Clause' : 'BSD-2-Clause'
  }
  return ''
}

/** 一个 Go 程序里的模块。 */
function goPackages(program) {
  const listed = run('go', ['version', '-m', program]).split('\n').map((line) => line.trim().split('\t'))
  const modules = []
  for (const [kind, path, version] of listed) {
    if (kind === 'dep') modules.push({ path, version })
    // "=>" 是上一行的替换：程序里实际用的是它。
    if (kind === '=>') Object.assign(modules.at(-1), { path, version })
  }
  if (modules.length === 0) throw new Error(`${program} lists no modules`)
  return modules.map(({ path, version }) => {
    const { Dir: directory } = JSON.parse(run('go', ['mod', 'download', '-json', `${path}@${version}`], join(root, 'src/hub')))
    const texts = textsIn(directory)
    return { name: path, version, license: recognize(texts), from: `https://pkg.go.dev/${path}@${version}`, authors: [], texts }
  })
}

function npmPackages() {
  const ui = join(root, 'src/node/ui')
  const { packages } = JSON.parse(readFileSync(join(ui, 'package-lock.json'), 'utf8'))
  return Object.entries(packages).filter(([path, entry]) => path !== '' && !entry.dev && !entry.devOptional).flatMap(([path, entry]) => {
    const directory = join(ui, path)
    // 只给别的平台用的可选依赖没有装，也就没有进入界面。
    if (!existsSync(directory) && entry.optional) return []
    const manifest = JSON.parse(readFileSync(join(directory, 'package.json'), 'utf8'))
    const repository = typeof manifest.repository === 'string' ? manifest.repository : manifest.repository?.url
    const name = path.slice(path.lastIndexOf('node_modules/') + 'node_modules/'.length)
    return [{
      name,
      version: entry.version,
      license: manifest.license ?? '',
      from: repository?.replace(/^git\+/, '').replace(/\.git$/, '') ?? `https://www.npmjs.com/package/${name}`,
      authors: [manifest.author?.name ?? manifest.author].filter(Boolean),
      texts: textsIn(directory),
    }]
  })
}

/** 两种语言的标准库与运行时也编进了程序；SQLite 在 libsqlite3-sys 与 modernc.org/sqlite 里，没有单独的包。 */
function runtimes() {
  const sysroot = run('rustc', ['--print', 'sysroot']).trim()
  const goroot = run('go', ['env', 'GOROOT']).trim()
  const rust = join(sysroot, 'share/doc/rust/licenses')
  const goLicense = [join(goroot, 'LICENSE'), join(goroot, '../LICENSE')].find(existsSync)
  return [
    {
      name: 'The Rust standard library', version: run('rustc', ['--version']).split(' ')[1], license: 'MIT OR Apache-2.0',
      from: 'https://github.com/rust-lang/rust', authors: ['The Rust Project Developers'],
      texts: existsSync(rust) ? [tidy(readFileSync(join(rust, 'Apache-2.0.txt'), 'utf8'))] : [],
    },
    {
      name: 'The Go standard library and runtime', version: run('go', ['env', 'GOVERSION']).trim().replace(/^go/, ''), license: 'BSD-3-Clause',
      from: 'https://go.dev', authors: ['The Go Authors'], texts: goLicense ? [tidy(readFileSync(goLicense, 'utf8'))] : [],
    },
    {
      name: 'SQLite', version: '', license: 'public domain', from: 'https://sqlite.org', authors: [],
      texts: ['The author disclaims copyright to this source code. SQLite is in the public domain: https://sqlite.org/copyright.html'],
    },
    ...bundledFiles(),
  ]
}

/** 不经包管理器来的：许可文字放在仓库里，文件名是 "<名字>@<版本>.txt"，第一行是许可标识，第二行是地址。 */
function bundledFiles() {
  const directory = join(root, 'src/node/app/bundle/licenses', options.target.includes('windows') ? 'windows' : 'macos')
  if (!existsSync(directory)) return []
  return readdirSync(directory).filter((name) => name.endsWith('.txt')).sort().map((file) => {
    const [license, from, ...text] = readFileSync(join(directory, file), 'utf8').split('\n')
    const [name, version = ''] = file.slice(0, -'.txt'.length).split('@')
    return { name, version, license, from, authors: [], texts: [tidy(text.join('\n'))] }
  })
}

const byName = (one, other) => one.name.localeCompare(other.name, 'en') || one.version.localeCompare(other.version, 'en')
const sections = [
  ['Runtimes and libraries', runtimes()],
  ['Rust packages', rustPackages().sort(byName)],
  ...options.go.map((program) => [`Go modules (${basename(program).replace(/\.exe$/, '')})`, goPackages(program).sort(byName)]),
  ['JavaScript packages (the interface)', npmPackages().sort(byName)],
]
const packages = sections.flatMap(([, entries]) => entries)

// 没有附带许可文字的包：用它声明的许可的标准文字。标准文字取自别的包原样附带的那一份，版权人写它自己的作者。
const standard = new Map()
for (const { license, texts } of packages) {
  if (texts.length === 1 && /^[\w.-]+$/.test(license) && !standard.has(license)) standard.set(license, texts[0])
}
const COPYRIGHT_LINE = /^\s*(copyright|\(c\)|©).*$/gim
for (const entry of packages) {
  const declared = entry.license === 'public domain' ? [] : licensesIn(entry.license)
  const unknown = declared.filter((name) => !ALLOWED.has(name))
  // "或"的表达式里有一项可用就够了；有"与"的时候每一项都要看过。
  const acceptable = entry.license.includes(' AND ') ? unknown.length === 0 : unknown.length < declared.length
  if (entry.license !== 'public domain' && !acceptable) {
    problems.push(`${entry.name} ${entry.version}: license "${entry.license}" has not been reviewed`)
  }
  if (entry.texts.length > 0) continue
  const chosen = ['MIT', 'BSD-3-Clause', 'Apache-2.0', 'MPL-2.0', 'ISC', 'Zlib'].find((name) => declared.includes(name) && standard.has(name))
  if (!chosen) {
    problems.push(`${entry.name} ${entry.version}: ships no license text and "${entry.license}" has no standard text here`)
    continue
  }
  const holder = entry.authors.map((author) => author.replace(/\s*<[^>]*>/, '')).join(', ') || `the ${entry.name} authors`
  const body = chosen === 'Apache-2.0' || chosen === 'MPL-2.0' ? standard.get(chosen) : standard.get(chosen).replace(COPYRIGHT_LINE, '')
  entry.texts = [`Copyright (c) ${holder}\n\n${body.replace(/\n{3,}/g, '\n\n').trim()}`]
}
if (problems.length > 0) {
  console.error(problems.map((problem) => `✗ ${problem}`).join('\n'))
  process.exit(1)
}

// 同样的文字只写一次，前面列出用它的包。
const groups = new Map()
for (const { name, version, texts } of packages) {
  for (const text of texts) {
    const key = createHash('sha256').update(text.replace(/\s+/g, ' ')).digest('hex')
    if (!groups.has(key)) groups.set(key, { text, users: new Set() })
    groups.get(key).users.add(`${name} ${version}`.trim())
  }
}
const label = ({ name, version, license, from }) => `${`${name} ${version}`.trim()}\n    ${license} — ${from}`
const rule = '='.repeat(80)
const output = [
  'Third-party software included in Amai',
  '',
  'Amai itself is available under the MIT License: https://github.com/Penrose0v0/Amai',
  'It includes the software below, unmodified. The list comes first, then the license texts. The source code of packages under the',
  'Mozilla Public License 2.0 is available at the address given for each of them.',
  ...sections.flatMap(([title, entries]) => ['', rule, title, rule, '', ...entries.map(label)]),
  ...[...groups.values()].flatMap(({ text, users }) => ['', rule, `Used by: ${[...users].join(', ')}`, '', text]),
  '',
].join('\n')
writeFileSync(options.out, output)
console.log(`✓ ${options.out}: ${packages.length} packages, ${groups.size} license texts, ${Math.round(output.length / 1024)} KB`)
