import { create, type MessageInitShape } from '@bufbuild/protobuf'
import { describe, expect, test } from 'vitest'
import { HubFailure, type HubConnectionSchema, HubPhase, IssueAction, IssueKind, type NodeStatus, NodeStatusSchema } from '@/gen/amai/node/v1/node_pb'
import { AssistantReadiness, type AssistantSettingsSchema, type AssistantStatusSchema, GetSettingsResponseSchema, ModelProvider, ModelSource } from '@/gen/amai/v1/settings_pb'
import { availabilityOf, type Remedy } from './availability'

/** Node 的状态：这个阶段会附带哪一条问题、哪几个办法，与 src/node/core/src/node/status.rs 相同。 */
function node(hub: MessageInitShape<typeof HubConnectionSchema>, ...issues: { kind: IssueKind; actions: IssueAction[]; detail?: string }[]) {
  return create(NodeStatusSchema, { hub, issues })
}
const process = (...actions: IssueAction[]) => ({ kind: IssueKind.HUB_PROCESS, actions })
const connection = { kind: IssueKind.HUB_CONNECTION, actions: [IssueAction.OPEN_DEVICES] }
const connected = node({ phase: HubPhase.CONNECTED })

type Assistant = NonNullable<MessageInitShape<typeof AssistantSettingsSchema>>
const settings = (assistant: Assistant, assistantStatus?: MessageInitShape<typeof AssistantStatusSchema>) =>
  create(GetSettingsResponseSchema, { settings: { assistant }, ...(assistantStatus ? { assistantStatus } : {}) })
const chatgpt = { source: ModelSource.CHATGPT_PLAN, chatgptModel: 'example-large' }
const onDevice = { source: ModelSource.API_KEY, provider: ModelProvider.OPENAI, openaiBaseUrl: 'http://127.0.0.1:11434/v1', openaiModel: 'local-model' }
const ready = settings({ model: chatgpt, cloudAcknowledged: true }, { readiness: AssistantReadiness.READY })

describe('the connection to the hub', () => {
  const remote = { remote: true, name: 'Demo Hub' }

  test.each<[string, NodeStatus, string, boolean, Remedy[]]>([
    ['starting', node({ phase: HubPhase.CONNECTING }), '正在连接…', true, []],
    ['taking over data', node({ phase: HubPhase.ADOPTING }, process(IssueAction.RELAUNCH)), '正在把现有的记录交给 Amai Hub', true, ['relaunch']],
    ['upgrading the database', node({ phase: HubPhase.UPGRADING_DATABASE, progressPercent: 40 }, process()), '正在升级数据库（40%）', true, []],
    ['restarting', node({ phase: HubPhase.RESTARTING, attempt: 2 }, process(IssueAction.RELAUNCH)), '正在重新启动（第 2 次）', true, ['relaunch']],
    ['not coming up', node({ phase: HubPhase.FAILED, failure: HubFailure.DATABASE_IN_USE }, process(IssueAction.RELAUNCH)), '主数据库正被其他程序使用', false, ['relaunch']],
    ['data of v0.2', node({ phase: HubPhase.FAILED, failure: HubFailure.LEGACY_DATA }, process(IssueAction.OPEN_DOWNLOADS)), '请先安装 Amai v0.3', false, ['downloads']],
    ['the app did not start', node({ phase: HubPhase.CONNECTED }, { kind: IssueKind.STARTUP, actions: [IssueAction.RELAUNCH], detail: 'keychain' }), '初始化失败：keychain', false, ['relaunch']],
    ['another device is unreachable', node({ ...remote, phase: HubPhase.UNREACHABLE }, connection), '连不上「Demo Hub」上的 Amai Hub', false, ['retry', 'devices']],
    ['no longer paired', node({ ...remote, phase: HubPhase.NEEDS_PAIRING }, connection), '需要重新配对', false, ['devices']],
    ['another hub at the address', node({ ...remote, phase: HubPhase.IDENTITY_CHANGED }, connection), '不是配对时的 Amai Hub', false, ['devices']],
    ['versions that do not fit', node({ ...remote, phase: HubPhase.INCOMPATIBLE, hubVersion: '9.0' }, connection), 'Hub 的版本（9.0）与这个 App 不兼容。', false, ['devices']],
  ])('%s', (_, status, reason, waiting, remedies) => {
    // 断开之前读到的设置还在，也不能拿它当结论；没有读到时更不能说成没有选模型。
    for (const found of [availabilityOf(status, ready), availabilityOf(status, undefined, true)]) {
      expect(found).toMatchObject({ state: 'disconnected', waiting, remedies })
      expect('reason' in found && found.reason).toContain(reason)
    }
  })

  test('issues that have nothing to do with answering do not matter', () => {
    const status = node(
      { phase: HubPhase.CONNECTED },
      { kind: IssueKind.SCREEN_RECORDING_PERMISSION, actions: [IssueAction.GRANT_SCREEN_RECORDING] },
      { kind: IssueKind.MODEL_NOT_CONFIGURED, actions: [IssueAction.OPEN_MODEL_SETTINGS] },
    )
    expect(availabilityOf(status, ready)).toEqual({ state: 'ready' })
  })

  test('a hub that is too old for the records of this device still answers', () => {
    expect(availabilityOf(node({ ...remote, phase: HubPhase.CONNECTED, needsUpdate: true }, connection), ready)).toEqual({ state: 'ready' })
  })

  test('nothing is claimed before the settings were read; when they cannot be read, the hub decides', () => {
    expect(availabilityOf(undefined, undefined)).toEqual({ state: 'unknown' })
    expect(availabilityOf(connected, undefined)).toEqual({ state: 'unknown' })
    expect(availabilityOf(connected, undefined, true)).toEqual({ state: 'ready' })
  })
})

describe('the model', () => {
  const choose = { state: 'setup', title: '先为助手选择一个模型', reason: '还没有选择 Agent 模型。请在设置的「助手」中选择。' }
  const confirm = { state: 'setup', title: '助手还没有准备好', reason: '所选模型在云端运行。请先在设置的「助手」中确认发送范围。' }

  test.each([
    ['ready', ready, { state: 'ready' }],
    ['nothing chosen', settings({}), choose],
    ['the hub says there is none', settings({ model: chatgpt }, { readiness: AssistantReadiness.NO_MODEL }), choose],
    ['sending is not confirmed', settings({ model: chatgpt }, { readiness: AssistantReadiness.CLOUD_NOT_ACKNOWLEDGED }), confirm],
  ])('%s', (_, response, expected) => {
    expect(availabilityOf(connected, response)).toEqual(expected)
  })

  test.each([
    [{ failureKind: 'missing_api_key' }, { source: ModelSource.API_KEY, provider: ModelProvider.OPENAI }, '未设置 OpenAI API Key'],
    [{ failureKind: 'usage_limit', failureDetail: '18:30 重置' }, chatgpt, '订阅额度已用尽：18:30 重置'],
    [{ failureKind: 'sign_in_required' }, chatgpt, '需要登录'],
    [{ failureKind: 'tool_not_found', failureDetail: '/opt/claude' }, { source: ModelSource.CLAUDE_CODE }, '找不到程序：/opt/claude'],
    [{ failureKind: 'something_new', failureDetail: 'details' }, chatgpt, '本地错误：details'],
  ])('cannot be used: %o', (failure, model, reason) => {
    const response = settings({ model, cloudAcknowledged: true }, { readiness: AssistantReadiness.UNAVAILABLE, ...failure })
    expect(availabilityOf(connected, response)).toEqual({ state: 'setup', title: '助手还没有准备好', reason })
  })

  // Hub 没有给出结论（没有接入助手的状态）时按设置本身判断。
  test.each([
    ['a cloud model that is not confirmed', { model: chatgpt }, confirm],
    ['a cloud model that is confirmed', { model: chatgpt, cloudAcknowledged: true }, { state: 'ready' }],
    ['a model on the same machine', { model: onDevice }, { state: 'ready' }],
    ['a model on another machine', { model: { ...onDevice, openaiBaseUrl: 'http://192.168.1.20:11434/v1' } }, confirm],
  ])('without a verdict from the hub: %s', (_, assistant, expected) => {
    expect(availabilityOf(connected, settings(assistant))).toEqual(expected)
  })
})
