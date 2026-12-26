import { create, type MessageInitShape } from '@bufbuild/protobuf'
import { timestampFromDate } from '@bufbuild/protobuf/wkt'
import { describe, expect, test } from 'vitest'
import { ObservationDetailSchema, ObservationHitSchema } from '@/gen/amai/v1/observation_pb'
import { appName, excerptText, keywordList, occurrenceText, recordNotes, technicalFacts } from './record-text'

const time = (text: string) => timestampFromDate(new Date(`${text}+09:00`))

test('an app without a name is shown by its identifier', () => {
  expect(appName({ appName: 'Safari', bundleId: 'com.apple.Safari' })).toBe('Safari')
  expect(appName({ appName: '', bundleId: 'com.example.tool' })).toBe('com.example.tool')
  expect(appName({})).toBe('未知应用')
})

test('a repeated record shows its span, a single one its moment', () => {
  const [firstSeen, lastSeen] = [time('2026-12-04T09:12:00'), time('2026-12-04T09:41:00')]
  expect(occurrenceText(create(ObservationHitSchema, { firstSeen, lastSeen, count: 4 }))).toBe('2026年12月4日 09:12–09:41')
  expect(occurrenceText(create(ObservationHitSchema, { firstSeen: lastSeen, lastSeen, count: 1 }))).toBe('2026年12月4日 09:41')
})

test('excerpts join blocks with a dot, and every keyword is marked on its own', () => {
  expect(excerptText('一 ⏎ 二⏎三')).toBe('一 · 二⏎三')
  expect(keywordList('  CRDT　冲突 \t合并 ')).toEqual(['CRDT', '冲突', '合并'])
})

const detail = (init: MessageInitShape<typeof ObservationDetailSchema>) => create(ObservationDetailSchema, { scope: 'window', ocrState: 'fresh', ...init })
const blocks = (count: number) => Array.from({ length: count }, (_, index) => ({ id: BigInt(index + 1), text: `${index}` }))

describe('notes about a record', () => {
  // 没有文字的原因各不相同：跳过、推迟、失败、过期，不能都说成"没有识别出文字"。
  test.each([
    ['skipped:app', 'app', '应用切换记录'],
    ['skipped:visual-duplicate', 'window', '跳过了文字识别'],
    ['deferred', 'window', '文字识别推迟到了之后'],
    ['failed:frame-expired', 'window', '原始画面已超过保留期限'],
    ['failed', 'window', '文字识别失败'],
    ['failed:timeout', 'window', '文字识别失败'],
    ['empty', 'window', '没有识别出文字'],
  ])('%s in %s says why there is no text', (ocrState, scope, reason) => {
    const notes = recordNotes(detail({ ocrState, scope }))
    expect(notes).toHaveLength(1)
    expect(notes[0]).toContain(reason)
  })

  test('mentions what was removed and what was cut off', () => {
    expect(recordNotes(detail({ blocks: blocks(1) }))).toEqual([])
    expect(recordNotes(detail({ blocks: blocks(1), redactionCount: 2, truncated: true }))).toEqual([
      '保存之前已经隐去 2 处密码、密钥等凭据。',
      '文字超出了存储上限，后面的部分没有保存。',
    ])
  })
})

test('technical details keep the raw values, and list a bounded number of blocks', () => {
  const facts = new Map(
    technicalFacts(
      detail({ id: 'obs-1', focused: true, axState: 'fresh', axTruncated: true, blocks: blocks(402), frame: { x: -12.6, y: 25, width: 1440.4, height: 900 } }),
    ).map(({ label, value }) => [label, value]),
  )
  expect(facts.get('记录标识')).toBe('obs-1')
  expect(facts.get('范围')).toBe('window · focused')
  expect(facts.get('辅助功能')).toBe('fresh · truncated')
  expect(facts.get('窗口范围')).toBe('-12, 25 · 1440×900')
  expect(facts.get('内容块标识')).toMatch(/^1, 2, .*, 40 …$/)
})
