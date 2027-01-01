import { create } from '@bufbuild/protobuf'
import { expect, test } from 'vitest'
import { HubConnectionSchema } from '@/gen/amai/node/v1/node_pb'
import { dayStatus, type DayFacts } from './day-status'

const at = (time: string) => new Date(`2026-12-04T${time}+09:00`)

/** 今天 14:30 结束了最后一条活动，14:50 还有屏幕记录。 */
const facts: DayFacts = {
  day: at('00:00:00'),
  isToday: true,
  lastActivityEnd: at('14:30:00'),
  latestObservation: at('14:50:00'),
  generationEnabled: true,
  processedUntil: undefined,
  recordingPaused: false,
  outdatedHub: undefined,
}

test('screen records after the last activity are waiting to be organized', () => {
  expect(dayStatus(facts)).toEqual({ kind: 'pending', since: at('14:30:00') })
  // 记忆生成已经看过那一刻：只是没有形成活动。
  expect(dayStatus({ ...facts, processedUntil: at('14:55:00') })).toBeUndefined()
  expect(dayStatus({ ...facts, processedUntil: at('14:45:00') })).toEqual({ kind: 'pending', since: at('14:30:00') })
})

test('the ends of the last activity and of the records need not match exactly', () => {
  expect(dayStatus({ ...facts, latestObservation: at('14:33:00') })).toBeUndefined()
  expect(dayStatus({ ...facts, latestObservation: at('14:33:01') })).toEqual({ kind: 'pending', since: at('14:30:00') })
})

test('nothing will be organized while memory generation is off', () => {
  expect(dayStatus({ ...facts, generationEnabled: false })).toEqual({ kind: 'generation-off' })
  expect(dayStatus({ ...facts, generationEnabled: false, processedUntil: at('14:55:00') })).toEqual({ kind: 'generation-off' })
})

test('paused recording is told only for today, and after what is still waiting', () => {
  const paused = { ...facts, recordingPaused: true }
  expect(dayStatus({ ...paused, processedUntil: at('14:55:00') })).toEqual({ kind: 'paused' })
  expect(dayStatus({ ...paused, processedUntil: at('14:55:00'), isToday: false })).toBeUndefined()
  expect(dayStatus(paused)).toEqual({ kind: 'pending', since: at('14:30:00') })
})

test('records that the hub cannot take explain today before anything else', () => {
  const hub = create(HubConnectionSchema, { name: 'Demo Hub', needsUpdate: true })
  expect(dayStatus({ ...facts, recordingPaused: true, outdatedHub: hub })).toEqual({ kind: 'hub-outdated', hub })
  expect(dayStatus({ ...facts, isToday: false, outdatedHub: hub })).toEqual({ kind: 'pending', since: at('14:30:00') })
})

test('a day with records but no activity at all', () => {
  const none = { ...facts, isToday: false, lastActivityEnd: undefined }
  expect(dayStatus(none)).toEqual({ kind: 'pending', since: undefined })
  expect(dayStatus({ ...none, generationEnabled: false })).toEqual({ kind: 'generation-off' })
})

test('without screen records, or when they cannot be looked up, there is nothing to tell', () => {
  expect(dayStatus({ ...facts, latestObservation: undefined })).toBeUndefined()
  expect(dayStatus({ ...facts, latestObservation: undefined, lastActivityEnd: undefined, generationEnabled: false })).toBeUndefined()
  // 不知道有没有开启时不说"没有开启"。
  expect(dayStatus({ ...facts, generationEnabled: undefined })).toEqual({ kind: 'pending', since: at('14:30:00') })
})
