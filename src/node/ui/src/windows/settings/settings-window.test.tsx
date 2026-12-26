import { act, screen, waitFor, within } from '@testing-library/react'
import { expect, test } from 'vitest'
import { SettingsPage, Window } from '@/gen/amai/node/v1/node_pb'
import { renderWithMock } from '@/test/render'
import { SettingsWindow } from './settings-window'

const selected = () => screen.getByRole('tab', { selected: true }).textContent

test('opens on the page shown last, however it was reached', async () => {
  const first = await renderWithMock(<SettingsWindow />)
  expect(selected()).toBe('通用')
  await first.user.click(screen.getByRole('tab', { name: '隐私' }))
  expect(selected()).toBe('隐私')
  first.unmount()

  const second = await renderWithMock(<SettingsWindow />)
  expect(selected()).toBe('隐私')
  await second.user.click(screen.getByRole('tab', { name: '模型' }))
  second.world.navigate(Window.SETTINGS, { case: 'settingsPage', value: SettingsPage.DEVICES })
  await waitFor(() => expect(selected()).toBe('设备'))
  second.unmount()

  await renderWithMock(<SettingsWindow />)
  expect(selected()).toBe('设备')
})

test('the menu opens it where it was: it does not say which page', async () => {
  const { user, world } = await renderWithMock(<SettingsWindow />)
  await user.click(screen.getByRole('tab', { name: '隐私' }))
  world.navigate(Window.SETTINGS, { case: 'settingsPage', value: SettingsPage.UNSPECIFIED })
  await act(async () => {
    await new Promise((resolve) => setTimeout(resolve, 50))
  })
  expect(selected()).toBe('隐私')
})

test('Ctrl+, asks for the window on Windows, also from the window itself', async () => {
  const { user, world } = await renderWithMock(<SettingsWindow />, { platform: 'windows' })
  await user.keyboard('{Control>},{/Control}')
  await waitFor(() => expect(world.opened).toEqual(['settings:UNSPECIFIED']))
})

test('a page that is not known opens the first one', async () => {
  localStorage.setItem('amai.settings-page', '99')
  await renderWithMock(<SettingsWindow />)
  expect(selected()).toBe('通用')
})

test('the pages whose settings are kept by the hub on another device say so', async () => {
  const { user } = await renderWithMock(<SettingsWindow />, { remote: '1' })
  const pages: string[] = []
  for (const { textContent: name } of screen.getAllByRole('tab')) {
    await user.click(screen.getByRole('tab', { name }))
    const page = screen.getByRole('tabpanel', { name })
    await waitFor(() => expect(within(page).getAllByRole('heading')).not.toHaveLength(0))
    if (within(page).queryByText(/^这些设置保存在「Demo Hub」上，对连接它的所有设备生效/)) pages.push(name)
  }
  expect(pages).toEqual(['模型', '助手', '隐私'])
})
