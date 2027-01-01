import { fireEvent, render, screen, waitFor, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { describe, expect, test } from 'vitest'
import { renderWithMock } from '@/test/render'
import { AnswerText } from './answer'

const show = (text: string) => renderWithMock(<AnswerText session="s">{text}</AnswerText>)
const formulas = (container: HTMLElement) => [...container.querySelectorAll('.katex')]
/** 公式的原文，KaTeX 把它留在 MathML 里，读屏与复制都用它。 */
const sourceOf = (formula: Element) => formula.querySelector('annotation')?.textContent

describe('text', () => {
  test('is laid out as Markdown', async () => {
    const { container } = await show('## 标题\n\n一段**重要**的话。\n\n1. 一\n2. 二\n\n| 列 | 值 |\n| - | - |\n| a | 1 |')
    expect(screen.getByText('标题')).toBeInTheDocument()
    expect(screen.getByText('重要').tagName).toBe('STRONG')
    expect(within(screen.getByRole('list')).getAllByRole('listitem')).toHaveLength(2)
    expect(within(screen.getByRole('table')).getByRole('cell', { name: '1' })).toBeInTheDocument()
    expect(formulas(container)).toHaveLength(0)
  })

  test('opens links outside, and never shows HTML or remote pictures', async () => {
    const { user, world, container } = await show('看[文档](https://example.com/docs)。<b onclick="x()">粗体</b>![图](https://example.com/track.png)')
    await user.click(screen.getByRole('link', { name: '文档' }))
    await waitFor(() => expect(world.opened).toHaveLength(1))
    expect(container.querySelector('img, b, a[href]')).toBeNull()
  })

  test('that is already there stays as it is while more arrives', () => {
    const { rerender } = render(<AnswerText session="s">{'第一段。\n\n第二'}</AnswerText>)
    const first = screen.getByText('第一段。')
    rerender(<AnswerText session="s">{'第一段。\n\n第二段。\n\n- 列表'}</AnswerText>)
    expect(screen.getByText('第一段。')).toBe(first)
    expect(screen.getByText('第二段。')).toBeInTheDocument()
    expect(screen.getByRole('listitem')).toHaveTextContent('列表')
  })
})

describe('pictures', () => {
  const file = (name: string) => screen.findByRole('button', { name: `放大「${name}」` })

  test('on the computer of the agent are shown, whatever is in their path', async () => {
    await show('![图表](/Users/demo/out/chart.png)\n\n![](<./第 1 版.png>)\n\n![甲](file:///tmp/a%20b.png)')
    const sources = (await Promise.all([file('图表'), file('第 1 版.png'), file('甲')])).map((one) => decodeURIComponent(one.querySelector('img')!.src))
    expect(sources.map((source) => /\/[^<]*\.png|\.\/[^<]*\.png|file:[^<]*\.png/.exec(source.replace('http://www.w3.org/2000/svg', ''))?.[0])).toEqual([
      expect.stringContaining('/Users/demo/out/chart.png'),
      expect.stringContaining('./第 1 版.png'),
      expect.stringContaining('/tmp/a b.png'),
    ])
  })

  test('that cannot be had say where they are', async () => {
    await show('![图表](/Users/demo/out/chart.png)')
    fireEvent.error((await file('图表')).querySelector('img')!)
    expect(screen.getByText('图片显示不了：/Users/demo/out/chart.png')).toBeInTheDocument()
  })

  test('on the web are a link: fetching one would tell its address to someone', async () => {
    const { container } = await show('![图](https://example.com/track.png) ![乙](data:image/png;base64,AA) ![丙](amai-image://localhost/1)')
    expect(screen.getByRole('link', { name: '图' })).toBeInTheDocument()
    expect(container.querySelector('img')).toBeNull()
  })

  test('of a conversation that can only be read are only named', async () => {
    const { container } = await renderWithMock(<AnswerText session={undefined}>![图表](/tmp/chart.png)</AnswerText>)
    expect(container.querySelector('img')).toBeNull()
    expect(container).toHaveTextContent('图表')
  })
})

describe('code', () => {
  test('is copied exactly as written, without the language', async () => {
    const code = 'let price = "$5 or $6"\n\n\tprint(price)'
    const { user, container } = await show(`看这里：\n\n\`\`\`swift\n${code}\n\`\`\``)
    expect(screen.getByText('swift')).toBeInTheDocument()
    expect(container.querySelector('pre')?.textContent).toBe(code)
    await user.click(screen.getByRole('button', { name: '复制代码' }))
    expect(await navigator.clipboard.readText()).toBe(code)
    expect(await screen.findByRole('button', { name: '已复制' })).toBeInTheDocument()
    expect(formulas(container)).toHaveLength(0)
  })

  test('is shown as code while its end has not arrived yet', async () => {
    const { container } = await show('```python\nfor x in y:')
    expect(container.querySelector('pre')?.textContent).toBe('for x in y:')
  })

  test('that cannot be copied does not say it was', async () => {
    const user = userEvent.setup()
    await show('```\nx\n```')
    const write = navigator.clipboard.writeText.bind(navigator.clipboard)
    navigator.clipboard.writeText = () => Promise.reject(new DOMException('denied', 'NotAllowedError'))
    await user.click(screen.getByRole('button', { name: '复制代码' }))
    expect(screen.getByRole('button', { name: '复制代码' })).toBeInTheDocument()
    expect(screen.queryByRole('button', { name: '已复制' })).not.toBeInTheDocument()
    navigator.clipboard.writeText = write
  })
})

describe('formulas', () => {
  test('are typeset in the line and on their own', async () => {
    const { container } = await show('质能方程 $E = mc^2$，以及\n\n$$\n\\int_0^1 x^2 \\,dx = \\frac{1}{3}\n$$\n\n和 \\(a_1\\)。')
    await waitFor(() => expect(formulas(container)).toHaveLength(3))
    expect(formulas(container).map(sourceOf)).toEqual(['E = mc^2', '\\int_0^1 x^2 \\,dx = \\frac{1}{3}', 'a_1'])
    expect(container.querySelectorAll('.katex-display')).toHaveLength(1)
  })

  test('amounts of money are not formulas', async () => {
    const { container } = await show('从 $5 涨到 $10，每月 $1,200。')
    expect(screen.getByText('从 $5 涨到 $10，每月 $1,200。')).toBeInTheDocument()
    expect(formulas(container)).toHaveLength(0)
  })

  test('are shown as written until they are complete', async () => {
    const { container, rerender } = render(<AnswerText session="s">{'结果是\n\n$$\n\\frac{1}{'}</AnswerText>)
    expect(screen.getByText('\\frac{1}{')).toBeInTheDocument()
    expect(formulas(container)).toHaveLength(0)
    rerender(<AnswerText session="s">{'结果是\n\n$$\n\\frac{1}{2}\n$$'}</AnswerText>)
    await waitFor(() => expect(formulas(container)).toHaveLength(1))
  })

  test('that cannot be typeset stay readable', async () => {
    const { container } = await show('公式 $\\notacommand{x}$ 与 $y^2$')
    await waitFor(() => expect(formulas(container)).toHaveLength(1))
    expect(screen.getByText('\\notacommand{x}')).toBeInTheDocument()
    expect(container).not.toHaveTextContent('ParseError')
  })

  test('cannot bring in links or pictures', async () => {
    const { container } = await show('$\\href{https://example.com}{x}$ $\\includegraphics{https://example.com/a.png}$ $z$')
    await waitFor(() => expect(formulas(container).map(sourceOf)).toContain('z'))
    expect(container.querySelector('a, img')).toBeNull()
  })
})
