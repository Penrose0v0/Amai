import { screen, waitFor } from '@testing-library/react'
import { expect, test } from 'vitest'
import { Window } from '@/gen/amai/node/v1/node_pb'
import { renderWithMock } from '@/test/render'
import { MainWindow } from './main-window'

const selected = () => screen.getAllByRole('radio').find((radio) => radio.getAttribute('aria-checked') === 'true')?.textContent

test('opens on memories and switches pages with the control and the keyboard', async () => {
  const { user } = await renderWithMock(<MainWindow />)
  expect(selected()).toBe('记忆')

  await user.click(screen.getByRole('radio', { name: '屏幕记录' }))
  expect(selected()).toBe('屏幕记录')
  expect(await screen.findByRole('main', { name: '屏幕记录' })).toBeVisible()

  await user.keyboard('{Meta>}1{/Meta}')
  expect(selected()).toBe('活动')
})

test('keeps the search text of each page and clears it when jumping to a position', async () => {
  const { user, world } = await renderWithMock(<MainWindow />)
  await user.type(screen.getByRole('searchbox', { name: '搜索人物与记忆' }), '设计')
  await user.click(screen.getByRole('radio', { name: '活动' }))
  expect(screen.getByRole('searchbox', { name: '搜索活动' })).toHaveValue('')
  await user.click(screen.getByRole('radio', { name: '记忆' }))
  expect(screen.getByRole('searchbox', { name: '搜索人物与记忆' })).toHaveValue('设计')

  world.navigate(Window.MAIN, { case: 'memoryCategory', value: { category: 'work' } })
  await waitFor(() => expect(screen.getByRole('searchbox', { name: '搜索人物与记忆' })).toHaveValue(''))
})
