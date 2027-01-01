/** 对话框什么时候关闭、关闭之后焦点回到哪里。用键盘的人靠它知道自己在页面的什么地方。 */
import { fireEvent, screen, waitFor } from '@testing-library/react'
import { useEffect, useRef, useState } from 'react'
import { expect, test } from 'vitest'
import { renderWithMock } from '@/test/render'
import { Button } from './button'
import { ConfirmDialog, Dialog, DialogContent } from './dialog'
import { Input } from './input'
import { Menu, MenuContent, MenuItem, MenuTrigger } from './menu'

/** 几种打开的方式，全部由状态控制，没有 `DialogTrigger`。 */
function Page() {
  const [open, setOpen] = useState<'confirm' | 'edit' | 'create'>()
  const [created, setCreated] = useState(false)
  const close = () => setOpen(undefined)
  return (
    <>
      <Button onClick={() => setOpen('confirm')}>删除</Button>
      <Button onClick={() => setOpen('create')}>新建</Button>
      <Menu>
        <MenuTrigger>更多</MenuTrigger>
        <MenuContent>
          <MenuItem onSelect={() => setOpen('edit')}>编辑</MenuItem>
        </MenuContent>
      </Menu>
      {created ? <Created /> : null}
      <ConfirmDialog open={open === 'confirm'} onOpenChange={close} title="删除？" confirmLabel="确定" onConfirm={close} />
      <Dialog open={open === 'edit'} onOpenChange={close}>
        <DialogContent title="编辑">
          <Input autoFocus aria-label="名称" />
        </DialogContent>
      </Dialog>
      <Dialog open={open === 'create'} onOpenChange={close}>
        <DialogContent title="新建">
          <Button
            onClick={() => {
              close()
              setCreated(true)
            }}
          >
            保存
          </Button>
        </DialogContent>
      </Dialog>
    </>
  )
}

/** 保存之后出现、把焦点放到自己身上的内容。 */
function Created() {
  const section = useRef<HTMLElement>(null)
  useEffect(() => section.current?.focus(), [])
  return <section ref={section} tabIndex={-1} aria-label="新建的内容" />
}

test('a confirmation gives the focus back to the button that opened it', async () => {
  const { user } = await renderWithMock(<Page />)
  const opener = screen.getByRole('button', { name: '删除' })
  await user.click(opener)
  expect(await screen.findByRole('button', { name: '取消' })).toHaveFocus()
  await user.keyboard('{Escape}')
  await waitFor(() => expect(opener).toHaveFocus())
})

test('a dialog opened from a menu gives the focus back to the button of the menu', async () => {
  const { user } = await renderWithMock(<Page />)
  const menu = screen.getByRole('button', { name: '更多' })
  await user.click(menu)
  await user.click(await screen.findByRole('menuitem', { name: '编辑' }))
  const field = await screen.findByRole('textbox', { name: '名称' })
  await waitFor(() => expect(field).toHaveFocus())
  await user.keyboard('{Escape}')
  await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull())
  await waitFor(() => expect(menu).toHaveFocus())
})

test('what is typed right after a menu opened the dialog is not selected, so the next key does not replace it', async () => {
  const { user } = await renderWithMock(<Page />)
  await user.click(screen.getByRole('button', { name: '更多' }))
  // 不经过 user-event：它在每一步之后都让出一次，菜单归还焦点会发生在打字之前。
  fireEvent.keyDown(await screen.findByRole('menuitem', { name: '编辑' }), { key: 'Enter' })
  const field = screen.getByRole<HTMLInputElement>('textbox', { name: '名称' })
  expect(field).toHaveFocus()
  fireEvent.change(field, { target: { value: '周' } })
  await waitFor(() => expect(screen.queryByRole('menu', { hidden: true })).toBeNull())
  await new Promise((resolve) => setTimeout(resolve, 20))
  expect(field).toHaveFocus()
  expect([field.selectionStart, field.selectionEnd]).toEqual([1, 1])
})

test('escape that belongs to the input method leaves the dialog open', async () => {
  const { user } = await renderWithMock(<Page />)
  await user.click(screen.getByRole('button', { name: '更多' }))
  await user.click(await screen.findByRole('menuitem', { name: '编辑' }))
  const field = await screen.findByRole('textbox', { name: '名称' })
  await user.type(field, '写了一半')
  fireEvent.keyDown(field, { key: 'Escape', keyCode: 229 })
  expect(field).toHaveValue('写了一半')
  await user.keyboard('{Escape}')
  await waitFor(() => expect(field).not.toBeInTheDocument())
})

test('a dialog that appears just after its menu is gone knows the button of the menu too', async () => {
  const { user } = await renderWithMock(<Page />)
  const opener = screen.getByRole('button', { name: '更多' })
  await user.click(opener)
  const menu = await screen.findByRole('menu')
  // 菜单收起时焦点先落到页面上，下一个宏任务里才还给按钮；加载好的对话框可能赶在它前面渲染。
  const place = menu.parentElement!
  place.remove()
  expect(document.body).toHaveFocus()
  document.body.append(place)
  fireEvent.click(screen.getByRole('menuitem', { name: '编辑' }))
  expect(await screen.findByLabelText('名称')).toHaveFocus()
  await user.keyboard('{Escape}')
  await waitFor(() => expect(opener).toHaveFocus())
})

test('content that takes the focus while the dialog closes keeps it', async () => {
  const { user } = await renderWithMock(<Page />)
  await user.click(screen.getByRole('button', { name: '新建' }))
  await user.click(await screen.findByRole('button', { name: '保存' }))
  await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull())
  // Radix 在下一个宏任务里才归还焦点。
  await new Promise((resolve) => setTimeout(resolve, 20))
  expect(screen.getByRole('region', { name: '新建的内容' })).toHaveFocus()
})
