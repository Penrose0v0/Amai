import { describe, expect, test } from 'vitest'
import { MATH_MARK, markMath, splitBlocks } from './blocks'

/** 行内公式标成代码之后的样子。 */
const inline = (tex: string) => `\`${MATH_MARK}${tex}\``
const display = (...lines: string[]) => ['```math', ...lines, '```'].join('\n')

describe('inline formulas', () => {
  test.each([
    ['质能方程 $E = mc^2$ 很有名', `质能方程 ${inline('E = mc^2')} 很有名`],
    ['\\(a_1 * b_1\\) 与 \\( x \\)', `${inline('a_1 * b_1')} 与 ${inline('x')}`],
    ['句子里的 $$x^2$$ 也按行内排', `句子里的 ${inline('x^2')} 也按行内排`],
    ['$$x$$ 是未知数', `${inline('x')} 是未知数`],
    ['the $n$-th and $\\$$ sign', `the ${inline('n')}-th and ${inline('\\$')} sign`],
    // 反引号出现在公式里时，外面用更长的一串。
    ["$\\text{a`b}$", `\`\`${MATH_MARK}\\text{a\`b}\`\``],
  ])('%s', (source, marked) => {
    expect(markMath(source)).toBe(marked)
  })

  test.each([
    '花了 $5 和 $10',
    'between $5-$10 per month',
    '$ 开头是空格 $',
    '从 US$5 到 US$10',
    '转义的 \\$5 和 \\$6',
    '代码 `$HOME/$USER` 与 ``a ` $x$``',
    '只写了一半 $x^2 +',
    '没有任何公式的一句话',
    `太长的不是公式 $a${' b'.repeat(250)}$`,
  ])('are not found in: %s', (source) => {
    expect(markMath(source)).toBe(source)
  })

  test('keep their bars inside a table cell', () => {
    expect(markMath('| 绝对值 | $|x| \\le \\|y\\|$ |')).toBe(`| 绝对值 | ${inline('\\|x\\| \\le \\Vert y\\Vert')} |`)
  })
})

describe('display formulas', () => {
  test.each([
    ['$$x = 1$$', display('x = 1')],
    ['\\[ x = 1 \\].', display('x = 1')],
    ['$$\nx = 1 \\\\\n\ny = 2\n$$', display('x = 1 \\\\', 'y = 2')],
    ['结果是：$$\nx\n$$', `结果是：\n${display('x')}`],
    ['\\[\nx\n\\]\n其中 $x$ 是未知数', `${display('x')}\n其中 ${inline('x')} 是未知数`],
    ['$$\nx\n$$ 其中 $x$ 已知', `${display('x')}\n其中 ${inline('x')} 已知`],
    ['> $$\n> x\n> $$', '> ```math\n> x\n> ```'],
    ['1. 先算\n   $$\n   x\n   $$\n2. 再算 $$', '1. 先算\n   ```math\n   x\n   ```\n2. 再算\n   ```math-open'],
    ['- $$x$$', '- ```math\n  x\n  ```'],
  ])('%s', (source, marked) => {
    expect(markMath(source)).toBe(marked)
  })

  test('still being written are marked as open', () => {
    expect(markMath('因此\n$$\n\\frac{a}{')).toBe('因此\n```math-open\n\\frac{a}{')
  })

  test('that never end do not swallow the rest of the answer', () => {
    const source = '$$\n\n第一段\n\n第二段'
    expect(markMath(source)).toBe(source)
  })

  test.each(['```sh\necho $$\nkill $PID $x$\n```', '~~~\n$$\nx\n$$\n~~~', '行内的 ```$x$``` 代码'])('are left alone in code: %s', (source) => {
    expect(markMath(source)).toBe(source)
  })
})

describe('blocks', () => {
  const answer = [
    '# 标题',
    '一段话，\n接着第二行。',
    '- 一\n- 二\n\n  二的第二段\n\n- 三',
    '```swift\nlet a = 1\n\nlet b = 2\n```',
    '| a | b |\n|---|---|\n| 1 | 2 |',
    '1. 甲\n\n   ```sh\n   ls\n\n   pwd\n   ```\n\n2. 乙',
    '> 引用',
    '最后一段。',
  ]

  test('are split between paragraphs, not inside lists or code', () => {
    const blocks = splitBlocks(answer.join('\n\n'))
    expect(blocks.map((block) => block.trimEnd())).toEqual(answer)
    expect(blocks.join('\n')).toBe(answer.join('\n\n'))
  })

  test('already written ones stay the same while the text grows', () => {
    const text = answer.join('\n\n')
    let before: string[] = []
    for (let length = 1; length <= text.length; length += 1) {
      const blocks = splitBlocks(text.slice(0, length))
      // 除了最后一块，之前切好的都不再变（新的一行还没写全时，可能先并进上一块再分出来）。
      const settled = Math.max(0, before.length - 2)
      expect(blocks.slice(0, settled)).toEqual(before.slice(0, settled))
      before = blocks
    }
  })

  test('stay together when links refer to definitions elsewhere', () => {
    const text = '见[说明][1]。\n\n另一段。\n\n[1]: https://example.com'
    expect(splitBlocks(text)).toEqual([text])
  })
})
