import { create, type MessageInitShape } from '@bufbuild/protobuf'
import { afterEach, describe, expect, test } from 'vitest'
import { ConfigRule, ConfigUnit, HubPhase, IssueKind, IssueSchema, NodeStatusSchema, type ConfigProblemSchema } from '@/gen/amai/node/v1/node_pb'
import { setLocale } from '@/lib/i18n'
import { issueText } from './issue-text'

describe('a hub on another device whose version does not fit', () => {
  const text = (hubVersion: string, appVersion: string, phase = HubPhase.INCOMPATIBLE) =>
    issueText(
      create(IssueSchema, { kind: IssueKind.HUB_CONNECTION }),
      create(NodeStatusSchema, { hub: { phase, remote: true, name: 'Demo Hub', hubVersion }, appVersion }),
    )

  test.each([
    ['0.9.4', '0.10.0', '那台 Mac 上的 Amai 版本太旧，请先更新。'],
    ['0.10.0', '0.9.4', '这台 Mac 上的 Amai 版本太旧，请先更新。'],
  ])('%s and this app %s: the older side has to be updated', (hubVersion, appVersion, note) => {
    expect(text(hubVersion, appVersion)).toEqual({ message: `Hub 的版本（${hubVersion}）与这个 App 不兼容。`, notes: [note] })
  })

  test('a hub too old for the records of this device is said to be so, though it is connected', () => {
    const { message, notes } = text('0.5.0', '0.6.0', HubPhase.CONNECTED)
    expect(message).toBe('「Demo Hub」上的 Amai 版本太旧，还收不下这台 Mac 的记录。记录先保存在这台 Mac 上，那边更新之后自动补传。')
    expect(notes).toEqual([])
  })

  test('nothing is guessed when the versions do not tell, or when they are not the problem', () => {
    expect(text('0.6.0', '0.6.0').notes).toEqual([])
    expect(text('', '0.6.0').notes).toEqual([])
    expect(text('0.5.0', '0.6.0', HubPhase.UNREACHABLE).notes).toEqual([])
  })
})

describe('a configuration file with values that cannot be used', () => {
  type Problem = MessageInitShape<typeof ConfigProblemSchema>
  const text = (...configProblems: Problem[]) =>
    issueText(create(IssueSchema, { kind: IssueKind.CONFIG, configProblems }), create(NodeStatusSchema))
  const INTERVAL: Problem = { item: 'screen.interval', rule: ConfigRule.ONE_OF, values: ['1', '5', '60'], unit: ConfigUnit.SECONDS }
  const REST = '其余的设置照常使用，原文件没有改动。'

  afterEach(() => setLocale('zh-Hans'))

  test('says for each of them what may be written there', () => {
    const cases: [Problem, string][] = [
      [INTERVAL, 'screen.interval 只能是 1、5、60 秒。'],
      [{ item: 'screen.trigger', rule: ConfigRule.ONE_OF, values: ['"events"', '"timer"'] }, 'screen.trigger 只能是 "events"、"timer"。'],
      [{ item: 'screen.encodeQuality', rule: ConfigRule.BETWEEN, values: ['0', '1'] }, 'screen.encodeQuality 必须在 0 到 1 之间。'],
      [{ item: 'observations.ocrDutyCycle', rule: ConfigRule.ABOVE_UP_TO, values: ['0', '1'] }, 'observations.ocrDutyCycle 必须大于 0 且不超过 1。'],
      [{ item: 'spool.maxBytes', rule: ConfigRule.AT_LEAST, values: ['67108864'], unit: ConfigUnit.BYTES }, 'spool.maxBytes 不能小于 67108864 字节。'],
      [{ item: 'memory.root', rule: ConfigRule.ABSOLUTE_PATH }, 'memory.root 必须是绝对路径或以 ~ 开头。'],
    ]
    const { message, notes } = text(...cases.map(([problem]) => problem))
    expect(message).toBe(`配置文件里有不能用的值，已使用默认值：${cases.map(([{ item }]) => item).join(', ')}`)
    expect(notes).toEqual([...cases.map(([, note]) => note), REST])
  })

  test('names only the item when it could not be understood at all', () => {
    expect(text({ item: 'spool' })).toEqual({ message: '配置文件里有不能用的值，已使用默认值：spool', notes: [REST] })
    expect(text({ item: 'config.json' }).message).toBe('配置文件读不出来，全部使用了默认值。')
  })

  test.each([
    ['en', 'screen.interval must be one of 1, 5, 60 s.'],
    ['ja', 'screen.interval に使える値：1、5、60 秒'],
  ] as const)('reads well in %s', async (locale, note) => {
    await setLocale(locale)
    expect(text(INTERVAL).notes[0]).toBe(note)
  })
})
