import { expect, test } from 'vitest'
import { eraseRange, screenRange, shiftDay } from './day'

const at = (time: string) => new Date(`2026-12-${time}+09:00`)
const now = at('04T18:00:00')

test('days are counted on the calendar', () => {
  expect(shiftDay('2026-12-04', -1)).toBe('2026-12-03')
  expect(shiftDay('2026-12-31', 1)).toBe('2027-01-01')
  expect(shiftDay('2028-03-01', -1)).toBe('2028-02-29')
})

test('erasing from the activity page starts from the last hour of the day', () => {
  expect(eraseRange('2026-12-04', now)).toEqual({ from: at('04T17:00:00'), to: now })
  expect(eraseRange('2026-12-02', now)).toEqual({ from: at('02T23:00:00'), to: at('03T00:00:00') })
})

test('the screen records of a day end before midnight and never in the future', () => {
  expect(screenRange('2026-12-04', now)).toEqual({ from: at('04T00:00:00'), to: now })
  expect(screenRange('2026-12-02', now)).toEqual({ from: at('02T00:00:00'), to: at('02T23:59:59') })
})
