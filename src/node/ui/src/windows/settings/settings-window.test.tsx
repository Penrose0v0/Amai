import { screen, waitFor } from '@testing-library/react'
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

test('a page that is not known opens the first one', async () => {
  localStorage.setItem('amai.settings-page', '99')
  await renderWithMock(<SettingsWindow />)
  expect(selected()).toBe('通用')
})
