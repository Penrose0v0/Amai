import { act, fireEvent, screen, waitFor, within } from '@testing-library/react'
import { useState } from 'react'
import { describe, expect, test, vi } from 'vitest'
import { PrivacyLevel } from '@/gen/amai/v1/common_pb'
import { setLocale } from '@/lib/i18n'
import { renderWithMock } from '@/test/render'
import { splitColumns } from './card'
import { FormRow, FormSection } from './form'
import { Inspector } from './inspector'
import { Highlighted } from './list'
import { Markdown } from './markdown'
import { ObservationImage } from './observation-image'
import { PrivacyLegend, PrivacyLevelMenu, PrivacyTopicExamples } from './privacy'
import { TabStrip } from './tab-strip'
import { SearchField } from './toolbar'
import { Switch } from './ui/choice'
import { ConfirmDialog, Dialog, DialogContent } from './ui/dialog'
import { DateTimeInput } from './ui/input'
import { Select } from './ui/menu'

describe('markdown from models and users', () => {
  test('renders structure, but no HTML, and of a picture only its description', async () => {
    const { container } = await renderWithMock(
      <Markdown>{'## 标题\n\n- 一\n- **二**\n\n<b>raw</b><script>alert(1)</script>\n\n![示意图](https://example.com/track.png)\n\n| a | b |\n|---|---|\n| 1 | 2 |'}</Markdown>,
    )
    expect(screen.getAllByRole('listitem')).toHaveLength(2)
    expect(screen.getByRole('table')).toBeInTheDocument()
    expect(screen.getByText('示意图')).toBeInTheDocument()
    expect(container.querySelector('img, script, b, a')).toBeNull()
  })

  test('opens links in the system browser, and only web links', async () => {
    const { user, world } = await renderWithMock(<Markdown>{'[site](https://example.com) and [file](file:///etc/passwd) and [run](javascript:alert(1))'}</Markdown>)
    const link = screen.getByRole('link')
    expect(link).toHaveAccessibleName('site')
    await user.click(link)
    await waitFor(() => expect(world.opened).toEqual(['https://example.com']))
  })

  test('is plain text inside something that is itself a button', async () => {
    await renderWithMock(<Markdown interactive={false}>{'[site](https://example.com)'}</Markdown>)
    expect(screen.queryByRole('link')).not.toBeInTheDocument()
    expect(screen.getByText('site')).toBeInTheDocument()
  })
})

test('search hits are marked regardless of case, and patterns are taken literally', async () => {
  const { container } = await renderWithMock(<Highlighted text="Swift 与 SWIFT (v6)" words={['swift', '(v6)', '']} />)
  expect([...container.querySelectorAll('mark')].map((mark) => mark.textContent)).toEqual(['Swift', 'SWIFT', '(v6)'])
  expect(container).toHaveTextContent('Swift 与 SWIFT (v6)')
})

test('cards go to the shorter column and keep their order', () => {
  expect(splitColumns([5, 1, 1, 4, 1], (height) => height)).toEqual([
    [5, 1],
    [1, 1, 4],
  ])
  expect(splitColumns([], () => 1)).toEqual([[], []])
})

describe('search field', () => {
  function Field({ submit }: { submit: (value: string) => void }) {
    const [value, setValue] = useState('')
    return <SearchField label="搜索" value={value} onValueChange={setValue} onSubmit={submit} />
  }

  test('submits with return and clears with escape', async () => {
    const submit = vi.fn()
    const { user } = await renderWithMock(<Field submit={submit} />)
    const field = screen.getByRole('searchbox')
    await user.type(field, '设计{Enter}')
    expect(submit).toHaveBeenLastCalledWith('设计')
    await user.keyboard('{Escape}')
    expect(field).toHaveValue('')
    expect(submit).toHaveBeenLastCalledWith('')
  })

  test.each([
    ['while composing', { isComposing: true }],
    ['that ended the composition, as WebKit sends them', { keyCode: 229 }],
  ])('leaves return and escape to the input method %s', async (_when, composing) => {
    const submit = vi.fn()
    const { user } = await renderWithMock(<Field submit={submit} />)
    const field = screen.getByRole('searchbox')
    await user.type(field, '设计')
    fireEvent.keyDown(field, { key: 'Enter', ...composing })
    fireEvent.keyDown(field, { key: 'Escape', ...composing })
    expect(submit).not.toHaveBeenCalled()
    expect(field).toHaveValue('设计')
  })
})

describe('inspector', () => {
  test('closes with escape, unless a dialog above it is open', async () => {
    const close = vi.fn()
    function Page() {
      const [open, setOpen] = useState(true)
      return (
        <>
          <Inspector title="详情" onClose={close}>
            x
          </Inspector>
          <Dialog open={open} onOpenChange={setOpen}>
            <DialogContent title="上面的对话框" />
          </Dialog>
        </>
      )
    }
    const { user } = await renderWithMock(<Page />)
    await user.keyboard('{Escape}')
    expect(close).not.toHaveBeenCalled()
    await waitFor(() => expect(screen.queryByRole('dialog')).not.toBeInTheDocument())
    await user.keyboard('{Escape}')
    expect(close).toHaveBeenCalledOnce()
  })
})

describe('confirmation', () => {
  const props = { title: '删除？', confirmLabel: '删除', destructive: true, onConfirm: () => undefined }

  test('puts the focus on cancel first', async () => {
    await renderWithMock(<ConfirmDialog open onOpenChange={() => undefined} {...props} />)
    expect(screen.getByRole('button', { name: '取消' })).toHaveFocus()
  })

  test('stays open while it is running, and shows what went wrong', async () => {
    const change = vi.fn()
    const { user, rerender } = await renderWithMock(<ConfirmDialog open pending onOpenChange={change} {...props} />)
    await user.keyboard('{Escape}')
    expect(change).not.toHaveBeenCalled()
    expect(screen.getByRole('button', { name: '删除' })).toBeDisabled()
    rerender(<ConfirmDialog open error="没有删除" onOpenChange={change} {...props} />)
    expect(screen.getByRole('alert')).toHaveTextContent('没有删除')
  })
})

test('a locked dialog cannot be dismissed', async () => {
  const change = vi.fn()
  const { user } = await renderWithMock(
    <Dialog open onOpenChange={change}>
      <DialogContent title="正在删除" locked />
    </Dialog>,
  )
  await user.keyboard('{Escape}')
  expect(change).not.toHaveBeenCalled()
})

test('the focus returns to where it was when a dialog opened by state closes', async () => {
  function Page() {
    const [open, setOpen] = useState<'dialog' | 'confirm'>()
    const close = () => setOpen(undefined)
    return (
      <>
        <button onClick={() => setOpen('dialog')}>编辑</button>
        <button onClick={() => setOpen('confirm')}>删除…</button>
        <Dialog open={open === 'dialog'} onOpenChange={close}>
          <DialogContent title="编辑活动" />
        </Dialog>
        <ConfirmDialog open={open === 'confirm'} onOpenChange={close} title="确认删除？" confirmLabel="删除" onConfirm={close} />
      </>
    )
  }
  const { user } = await renderWithMock(<Page />)
  for (const [name, role] of [
    ['编辑', 'dialog'],
    ['删除…', 'alertdialog'],
  ] as const) {
    await user.click(screen.getByRole('button', { name }))
    expect(screen.getByRole(role)).toContainElement(document.activeElement as HTMLElement)
    await user.keyboard('{Escape}')
    await waitFor(() => expect(screen.getByRole('button', { name })).toHaveFocus())
  }
})

test('a form row names and describes its control', async () => {
  const toggle = vi.fn()
  const { user } = await renderWithMock(
    <FormSection title="通用">
      <FormRow label="登录时打开" description="开机后自动开始记录。">
        {(control) => <Switch {...control} checked={false} onCheckedChange={toggle} />}
      </FormRow>
    </FormSection>,
  )
  const control = within(screen.getByRole('region', { name: '通用' })).getByRole('switch', { name: '登录时打开' })
  expect(control).toHaveAccessibleDescription('开机后自动开始记录。')
  await user.click(screen.getByText('登录时打开'))
  expect(toggle).toHaveBeenCalledWith(true)
})

test('tabs move with the arrow keys and stop at the ends', async () => {
  function Tabs() {
    const [value, setValue] = useState('a')
    return (
      <TabStrip
        aria-label="分类"
        value={value}
        onValueChange={setValue}
        items={[
          { value: 'a', label: '甲' },
          { value: 'b', label: '乙' },
        ]}
      />
    )
  }
  const { user } = await renderWithMock(<Tabs />)
  // 用鼠标选不拿走焦点：方向键留给下面的内容。
  await user.click(screen.getByRole('radio', { name: '甲' }))
  expect(document.body).toHaveFocus()
  screen.getByRole('radio', { name: '甲' }).focus()
  await user.keyboard('{ArrowRight}')
  expect(screen.getByRole('radio', { name: '乙' })).toBeChecked()
  expect(screen.getByRole('radio', { name: '乙' })).toHaveFocus()
  await user.keyboard('{ArrowRight}')
  expect(screen.getByRole('radio', { name: '乙' })).toBeChecked()
})

test('a select changes with the keyboard', async () => {
  const change = vi.fn()
  const { user } = await renderWithMock(
    <Select
      aria-label="语言"
      value="zh"
      onValueChange={change}
      options={[
        { value: 'zh', label: '中文' },
        { value: 'en', label: 'English' },
      ]}
    />,
  )
  screen.getByRole('combobox', { name: '语言' }).focus()
  await user.keyboard('{Enter}{ArrowDown}{Enter}')
  expect(change).toHaveBeenCalledWith('en')
})

test('a date keeps its value while the input is incomplete', async () => {
  const change = vi.fn()
  const { container } = await renderWithMock(<DateTimeInput value={new Date('2026-12-04T15:48:05+09:00')} onChange={change} />)
  const input = container.querySelector('input')!
  expect(input).toHaveValue('2026-12-04T15:48:05')
  fireEvent.change(input, { target: { value: '' } })
  expect(change).not.toHaveBeenCalled()
  fireEvent.change(input, { target: { value: '2026-12-04T16:00:00' } })
  expect(change).toHaveBeenCalledWith(new Date('2026-12-04T16:00:00+09:00'))
})

describe('privacy', () => {
  test('a level is chosen from the menu', async () => {
    const select = vi.fn()
    const { user } = await renderWithMock(<PrivacyLevelMenu level={PrivacyLevel.L1} label="这一块" onSelect={select} />)
    await user.click(screen.getByRole('button', { name: '这一块: L1 中' }))
    expect(screen.getAllByRole('menuitemradio').map((item) => item.textContent)).toEqual(['L0 低', 'L1 中', 'L2 高', 'L3 极高', 'L4 受保护'])
    expect(screen.getByRole('menuitemradio', { name: 'L1 中' })).toBeChecked()
    await user.click(screen.getByRole('menuitemradio', { name: 'L4 受保护' }))
    expect(select).toHaveBeenCalledWith(PrivacyLevel.L4)
  })

  test('the legend covers every level, and the examples mark what cannot be read', async () => {
    await renderWithMock(
      <>
        <PrivacyLegend />
        <PrivacyTopicExamples topics={['work']} />
      </>,
    )
    expect(screen.getByText('未分类')).toBeInTheDocument()
    expect(screen.getAllByText('助手和外部 Agent 读不到')).toHaveLength(1)
  })
})

test('an image that cannot be shown says why', async () => {
  const { container, world } = await renderWithMock(<ObservationImage id="preview-withheld" maxHeight={360} alt="" fallback={(issue) => <p>{issue}</p>} />)
  expect(world.store.observations.get('preview-withheld')?.image).toBe('withheld')
  fireEvent.error(container.querySelector('img')!)
  expect(await screen.findByText('withheld')).toBeInTheDocument()
})

test('changing the language updates what is on screen', async () => {
  await renderWithMock(<PrivacyTopicExamples topics={['work']} />)
  expect(screen.getByRole('heading', { name: '工作' })).toBeInTheDocument()
  await act(() => setLocale('en'))
  expect(screen.getByRole('heading', { name: 'Work' })).toBeInTheDocument()
})
