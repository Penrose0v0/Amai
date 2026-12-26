/** 设置页与引导的测试共用的操作。 */
import { screen } from '@testing-library/react'
import type { UserEvent } from '@testing-library/user-event'

/** 从下拉选择里选一项。 */
export async function choose(user: UserEvent, name: string, option: string): Promise<void> {
  await user.click(screen.getByRole('combobox', { name }))
  await user.click(await screen.findByRole('option', { name: option }))
}

/** 一段设置里的全部文字。 */
export function section(name: string): HTMLElement {
  return screen.getByRole('region', { name })
}
