import { fireEvent, screen, waitFor } from '@testing-library/react'
import { useState } from 'react'
import { expect, test } from 'vitest'
import { renderWithMock } from '@/test/render'
import { Input } from './input'
import { Select } from './menu'

function Page() {
  const [value, setValue] = useState('a')
  return (
    <>
      <Select
        aria-label="服务"
        value={value}
        onValueChange={setValue}
        options={[
          { value: 'a', label: '甲' },
          { value: 'b', label: '乙' },
        ]}
      />
      <Input aria-label="密钥" />
    </>
  )
}

test('choosing from a list gives the focus back to it, unless it has already gone elsewhere', async () => {
  const { user } = await renderWithMock(<Page />)
  const select = screen.getByRole('combobox', { name: '服务' })
  await user.click(select)
  await user.click(await screen.findByRole('option', { name: '乙' }))
  await waitFor(() => expect(select).toHaveFocus())

  await user.keyboard('{Enter}')
  // 不经过 user-event：它在每一步之后都让出一次，列表归还焦点会发生在去输入框之前。
  fireEvent.keyDown(await screen.findByRole('option', { name: '甲' }), { key: 'Enter' })
  const field = screen.getByRole('textbox', { name: '密钥' })
  field.focus()
  await new Promise((resolve) => setTimeout(resolve, 20))
  expect(select).toHaveTextContent('甲')
  expect(field).toHaveFocus()
})
