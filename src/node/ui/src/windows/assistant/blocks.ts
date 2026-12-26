/**
 * 回答在交给 Markdown 之前的两步整理：把公式标出来，再切成可以各自渲染的块。
 *
 * 公式必须先处理：`$a_1 * b_1$` 里的下划线与星号、`\\` 这样的转义，Markdown 会当成自己的记号改掉。标成代码之后内容原样保留，
 * 由 answer.tsx 认出来排版。
 *
 * 切块是为了长回答：每来一段文字只有最后一块变了，前面的不必重新解析。
 */

/** 行内公式写成代码时放在最前面的记号（私用区字符，正常的文字里没有）。 */
export const MATH_MARK = '\uE000'
/** 成块的公式写成代码块时的语言名。`OPEN_MATH` 是还没有写完的：只显示原文。 */
export const MATH = 'math'
export const OPEN_MATH = 'math-open'

/** 一行开头的引用记号与列表记号。 */
const QUOTES = /^(?: {0,3}> ?)*/
const MARKER = /^(\s*)((?:[-*+]|\d{1,9}[.)])\s+)?/
/** 围栏后面还有反引号的是写在一行里的代码，不是代码块。 */
const FENCE = /^\s*(`{3,}(?!.*`)|~{3,})/
/** 一行里写得太长的不是公式，多半是两处不相干的金额。 */
const LONGEST_INLINE = 400

/** 标出公式。代码块与行内代码里的 `$` 不动。 */
export function markMath(markdown: string): string {
  if (!/\$|\\[([]/.test(markdown)) return markdown
  const lines = markdown.split('\n')
  const out: string[] = []
  let fence: string | undefined
  for (let index = 0; index < lines.length; index += 1) {
    const line = lines[index]!
    const quotes = QUOTES.exec(line)![0]
    const content = line.slice(quotes.length)
    const mark = FENCE.exec(content)?.[1]
    if (fence !== undefined) {
      // 结束的围栏与开头的同一种、不比它短，后面没有别的内容。
      if (mark?.startsWith(fence) && content.trim() === mark) fence = undefined
      out.push(line)
      continue
    }
    if (mark) {
      fence = mark
      out.push(line)
      continue
    }
    const block = readDisplayMath(lines, index, quotes)
    if (block) {
      out.push(...block.lines)
      index = block.last
    } else {
      out.push(quotes + markInlineMath(content))
    }
  }
  return out.join('\n')
}

/** 从这一行开始的成块公式：`$$ … $$` 或 `\[ … \]`，可以写在一行里，也可以跨几行；开头的记号可以跟在一句话后面。 */
function readDisplayMath(lines: readonly string[], first: number, quotes: string): { lines: string[]; last: number } | undefined {
  const content = lines[first]!.slice(quotes.length)
  const [prefix, indent = '', marker = ''] = MARKER.exec(content)!
  const opening = /^(\$\$|\\\[)(.*)$/.exec(content.slice(prefix.length))
  const trailing = opening ? null : /^(.*\S)\s*(\$\$|\\\[)\s*$/.exec(content.slice(prefix.length))
  const opener = opening?.[1] ?? trailing?.[2]
  const before = trailing?.[1] ?? ''
  // 一句话末尾的 `$$` 也可能是句子里那一对的后一半。
  if (!opener || (opener === '$$' && before.split('$$').length % 2 === 0)) return undefined
  const closer = opener === '$$' ? '$$' : '\\]'

  const tex: string[] = []
  let rest = opening?.[2] ?? ''
  let last = first
  let after: string | undefined
  for (;;) {
    const end = rest.indexOf(closer)
    if (end >= 0) {
      tex.push(rest.slice(0, end))
      after = rest.slice(end + 2).trim()
      break
    }
    tex.push(rest)
    if (last + 1 >= lines.length) break
    last += 1
    rest = lines[last]!.slice(quotes === '' ? 0 : QUOTES.exec(lines[last]!)![0].length)
  }
  const isOpen = after === undefined
  // 一直没有结尾，中间又隔了空行：不是正在写的公式，照原样显示，不能把后面的正文都吞进来。
  if (isOpen && tex.join('\n').trim().includes('\n\n')) return undefined
  const isPunctuation = /^[.,;:!?。，；：！？、]*$/.test(after ?? '')
  // 后面还有话的是写在句子里的公式：`$$x$$ 是……`。
  if (last === first && !isPunctuation) return undefined

  // 列表项里的公式要与这一项的文字对齐，否则就断在列表外面了。
  const inner = quotes + indent + ' '.repeat(marker.length)
  const start = quotes + indent + marker
  const fence = `\`\`\`${isOpen ? OPEN_MATH : MATH}`
  return {
    lines: [
      ...(before === '' ? [start + fence] : [start + markInlineMath(before), inner + fence]),
      ...tex.map((part) => part.trim()).filter((part) => part !== '').map((part) => inner + part),
      ...(isOpen ? [] : [`${inner}\`\`\``]),
      ...(after === undefined || isPunctuation ? [] : [inner + markInlineMath(after)]),
    ],
    last,
  }
}

function markInlineMath(line: string): string {
  const inTable = line.trimStart().startsWith('|')
  let out = ''
  let at = 0
  while (at < line.length) {
    const next = line.slice(at).search(/[`\\$]/)
    if (next < 0) return out + line.slice(at)
    out += line.slice(at, at + next)
    at += next
    const [end, tex] = readInline(line, at)
    out += tex === undefined ? line.slice(at, end) : mathCode(tex, inTable)
    at = end
  }
  return out
}

/** 从 `at` 处的记号读起：返回读到哪里，是公式时连同里面的内容。 */
function readInline(line: string, at: number): [end: number, tex?: string] {
  const character = line[at]
  if (character === '`') {
    const run = /^`+/.exec(line.slice(at))![0]
    const close = new RegExp(`(?<!\`)${run}(?!\`)`, 'g')
    close.lastIndex = at + run.length
    return [close.exec(line) ? close.lastIndex : at + run.length]
  }
  if (character === '\\') {
    const closer = line[at + 1] === '(' ? '\\)' : line[at + 1] === '[' ? '\\]' : undefined
    const end = closer ? line.indexOf(closer, at + 2) : -1
    // 其余的反斜杠是转义：`\$` 是一个美元符号，不是公式的开头。
    return end > at + 2 ? [end + 2, line.slice(at + 2, end)] : [at + 2]
  }
  if (line.startsWith('$$', at)) {
    const end = line.indexOf('$$', at + 2)
    return end > at + 2 ? [end + 2, line.slice(at + 2, end)] : [at + 2]
  }
  const end = closingDollar(line, at)
  return end === undefined ? [at + 1] : [end + 1, line.slice(at + 1, end)]
}

/** `$5 and $10` 是金额：开头后面、结尾前面都不能是空白，结尾后面不能是数字。 */
function closingDollar(line: string, at: number): number | undefined {
  if (!/\S/.test(line[at + 1] ?? '')) return undefined
  for (let end = at + 1; end < line.length && end - at <= LONGEST_INLINE; end += 1) {
    if (line[end] === '\\') end += 1
    else if (line[end] === '$') return /\s/.test(line[end - 1]!) || /\d/.test(line[end + 1] ?? '') ? undefined : end
  }
  return undefined
}

function mathCode(tex: string, inTable: boolean): string {
  // 表格先按竖线分格，代码里的也算；写成 `\|` 的留在格子里，读出来还是竖线。
  const content = MATH_MARK + (inTable ? tex.replaceAll('\\|', '\\Vert ').replaceAll('|', '\\|') : tex).trim()
  const longest = Math.max(0, ...(content.match(/`+/g) ?? []).map((run) => run.length))
  const fence = '`'.repeat(longest + 1)
  return `${fence}${content}${content.endsWith('`') ? ' ' : ''}${fence}`
}

const LIST_ITEM = /^\s*(?:[-*+]|\d{1,9}[.)])\s/
const INDENTED = /^(?: {2,}|\t)/
/** 引用式链接与脚注的定义对整篇有效，切开就找不到了。 */
const DEFINITION = /^ {0,3}\[[^\]]+\]:/m

/** 切成块，合起来就是原来的内容。文字往后增长时，前面的块保持不变。 */
export function splitBlocks(markdown: string): string[] {
  if (DEFINITION.test(markdown)) return [markdown]
  const blocks: string[] = []
  let block: string[] = []
  let fence: string | undefined
  let blank = false
  for (const line of markdown.split('\n')) {
    const mark = FENCE.exec(line)?.[1]
    if (fence === undefined && blank && line.trim() !== '' && !continues(block, line)) {
      blocks.push(block.join('\n'))
      block = []
    }
    block.push(line)
    if (fence === undefined) {
      fence = mark
      blank = line.trim() === ''
    } else if (mark?.startsWith(fence) && line.trim() === mark) {
      fence = undefined
      blank = false
    }
  }
  blocks.push(block.join('\n'))
  return blocks
}

/** 空行之后的这一行仍属于前面那一块：缩进的内容，或同一个列表的下一项。 */
function continues(block: readonly string[], line: string): boolean {
  if (INDENTED.test(line)) return true
  return LIST_ITEM.test(line) && LIST_ITEM.test(block.findLast((previous) => previous.trim() !== '' && !INDENTED.test(previous)) ?? '')
}
