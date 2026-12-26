import { create } from '@bufbuild/protobuf'
import { describe, expect, test } from 'vitest'
import { HubPhase, IssueKind, IssueSchema, NodeStatusSchema } from '@/gen/amai/node/v1/node_pb'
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
