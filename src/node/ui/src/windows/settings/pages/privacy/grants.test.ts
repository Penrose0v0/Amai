import { Code, ConnectError } from '@connectrpc/connect'
import { describe, expect, test } from 'vitest'
import { PrivacyLevel } from '@/gen/amai/v1/common_pb'
import { AGENT_PRINCIPAL } from '@/lib/agent'
import { setLocale } from '@/lib/i18n'
import { MEMORY_TOPICS } from '@/lib/memory-categories'
import {
  agentKind,
  agentName,
  draftPrincipal,
  draftProblem,
  editingDraft,
  GRANT_SCOPES,
  grantErrorText,
  grantRequest,
  grantSummary,
  groupGrants,
  isEditable,
  needsConfirmation,
  newDraft,
  scopeName,
  topicNote,
  type Grant,
} from './grants'

const grant = (principal: string, scope: string, maxLevel = PrivacyLevel.L1, more: Partial<Grant> = {}): Grant => ({
  principal,
  scope,
  maxLevel,
  sensitiveConfirmed: false,
  allowsImages: false,
  ...more,
})

const CLIENT = 'external:mcp:claude-desktop'

describe('reading the grants', () => {
  test('agents and everything else are kept apart, without what the former assistant left', () => {
    const { agents, others } = groupGrants([
      grant('assistant', 'observation'),
      grant('assistant', 'activity'),
      grant('device:cli', 'observation'),
      grant('engine:chatgpt:example-large', 'engine', PrivacyLevel.L3),
      grant('external:', 'activity'),
      grant('external:notes-sync', 'memory:work'),
      grant(CLIENT, 'activity'),
      grant(CLIENT, 'observation'),
    ])
    expect(agents.map(({ principal, grants }) => [principal, grants.length])).toEqual([
      ['external:notes-sync', 1],
      [CLIENT, 2],
    ])
    expect(others.map(({ principal }) => principal)).toEqual(['device:cli', 'engine:chatgpt:example-large', 'external:'])
  })

  test('the agent behind the assistant is called by its name, but its grants are edited like any other', () => {
    expect([agentName(AGENT_PRINCIPAL), agentKind(AGENT_PRINCIPAL)]).toEqual(['Amai Agent', '助手'])
    expect([agentName(CLIENT), agentKind(CLIENT)]).toEqual(['claude-desktop', 'MCP 客户端'])
    const draft = newDraft([grant(AGENT_PRINCIPAL, 'observation')], AGENT_PRINCIPAL)
    expect(draftPrincipal(draft)).toBe(AGENT_PRINCIPAL)
    expect(draftProblem(draft, [])).toBeUndefined()
    expect(draftPrincipal(editingDraft(grant(AGENT_PRINCIPAL, 'observation')))).toBe(AGENT_PRINCIPAL)
  })

  test('scopes have names, unknown ones are shown as they are and cannot be edited', () => {
    expect(GRANT_SCOPES.map(scopeName)).toEqual(['感知数据', '活动记录', '记忆 · 综合', '记忆 · 工作', '记忆 · 目标', '记忆 · 社交', '记忆 · 健康', '记忆 · 财务'])
    expect(GRANT_SCOPES.every((scope) => isEditable(grant(CLIENT, scope)))).toBe(true)
    for (const scope of ['memory:', 'everything', '']) {
      expect(scopeName(scope)).toBeUndefined()
      expect(isEditable(grant(CLIENT, scope))).toBe(false)
    }
    expect(scopeName('engine')).toBe('Amai 的记忆生成')
    expect(isEditable(grant(CLIENT, 'engine'))).toBe(false)
  })

  test('the summary mentions images only where they matter', () => {
    expect(grantSummary(grant(CLIENT, 'activity', PrivacyLevel.L0, { allowsImages: true }))).toBe('上限 L0 低')
    expect(grantSummary(grant(CLIENT, 'observation'))).toBe('上限 L1 中 · 不含图像')
    expect(grantSummary(grant(CLIENT, 'observation', PrivacyLevel.L2, { sensitiveConfirmed: true, allowsImages: true }))).toBe('上限 L2 高 · 已确认开放 L2 · 允许图像')
  })
})

describe('activities and screen history are also limited by category', () => {
  const memories = MEMORY_TOPICS.map((topic) => grant(CLIENT, `memory:${topic}`))

  test('nothing to say when neither is granted, or when every category is', () => {
    expect(topicNote([])).toBeUndefined()
    expect(topicNote([grant(CLIENT, 'memory:work')])).toBeUndefined()
    expect(topicNote([grant(CLIENT, 'observation'), ...memories])).toBeUndefined()
  })

  test('without any category it is a warning', () => {
    expect(topicNote([grant(CLIENT, 'activity')])).toEqual({ text: '没有开放任何记忆类别：在活动记录和屏幕历史里，只读得到不涉及个人信息的内容。', isWarning: true })
  })

  test('names the categories that are missing', async () => {
    const some = [grant(CLIENT, 'activity'), ...memories.filter(({ scope }) => !/health|finance|social/.test(scope))]
    expect(topicNote(some)).toEqual({ text: '没有开放的类别：社交、健康和财务。活动记录和屏幕历史里涉及它们的内容也读不到。', isWarning: false })
    await setLocale('en')
    expect(topicNote(some)?.text).toMatch(/^Categories without access: Social, Health, and Finance\. /)
  })
})

describe('a draft', () => {
  const draft = newDraft([])

  test('starts with the lowest exposure', () => {
    expect(draft).toEqual({ kind: 'mcp', name: '', scope: 'observation', maxLevel: PrivacyLevel.L1, allowsImages: false })
  })

  test('for an agent that has grants starts with the first scope it lacks', () => {
    const grants = [grant(CLIENT, 'observation'), grant(CLIENT, 'activity'), grant(CLIENT, 'memory:general'), grant('external:notes-sync', 'memory:work')]
    expect(newDraft(grants, CLIENT)).toMatchObject({ kind: 'mcp', name: 'claude-desktop', scope: 'memory:work' })
    expect(newDraft(grants, 'external:notes-sync')).toMatchObject({ kind: 'other', name: 'notes-sync', scope: 'observation' })
    const all = GRANT_SCOPES.map((scope) => grant(CLIENT, scope))
    expect(draftProblem(newDraft(all, CLIENT), all)).toMatch(/已经有授权了/)
  })

  test('turns the name into an identifier, also when a whole identifier was pasted', () => {
    expect(draftPrincipal({ ...draft, name: ' claude-desktop ' })).toBe(CLIENT)
    expect(draftPrincipal({ ...draft, name: CLIENT })).toBe(CLIENT)
    expect(draftPrincipal({ ...draft, name: 'mcp:claude-desktop' })).toBe(CLIENT)
    expect(draftPrincipal({ ...draft, kind: 'other', name: 'external:notes-sync' })).toBe('external:notes-sync')
    for (const name of ['', '   ', 'two words', 'external:', 'external:mcp:']) expect(draftPrincipal({ ...draft, name }), name).toBeUndefined()
  })

  test('needs a usable name and must not repeat an existing grant', () => {
    const grants = [grant(CLIENT, 'observation')]
    expect(draftProblem(draft, grants)).toBe('请填写 Agent 的名称，名称里不能有空格。')
    expect(draftProblem({ ...draft, name: 'claude-desktop' }, grants)).toBe('这个 Agent 在这个范围已经有授权了，请直接修改那一条。')
    expect(draftProblem({ ...draft, name: 'claude-desktop', scope: 'activity' }, grants)).toBeUndefined()
    expect(draftProblem(editingDraft(grants[0]!), grants)).toBeUndefined()
  })

  test('L2 needs a confirmation unless this grant already had one', () => {
    expect(needsConfirmation(draft)).toBe(false)
    expect(needsConfirmation({ ...draft, maxLevel: PrivacyLevel.L2 })).toBe(true)
    expect(needsConfirmation({ ...editingDraft(grant(CLIENT, 'activity')), maxLevel: PrivacyLevel.L2 })).toBe(true)
    expect(needsConfirmation(editingDraft(grant(CLIENT, 'activity', PrivacyLevel.L2, { sensitiveConfirmed: true })))).toBe(false)
  })

  test('is written with exactly what was chosen', () => {
    const named = { ...draft, name: 'claude-desktop' }
    expect(grantRequest({ ...named, allowsImages: true })).toEqual({ principal: CLIENT, scope: 'observation', maxLevel: PrivacyLevel.L1, sensitiveConfirmed: false, allowsImages: true })
    // 图像授权只对感知数据有意义：换了范围之后不带过去。
    expect(grantRequest({ ...named, scope: 'memory:work', maxLevel: PrivacyLevel.L2, allowsImages: true })).toEqual({
      principal: CLIENT,
      scope: 'memory:work',
      maxLevel: PrivacyLevel.L2,
      sensitiveConfirmed: true,
      allowsImages: false,
    })
  })

  test('a grant the hub does not allow is told apart from other failures', () => {
    expect(grantErrorText(new ConnectError('level 4 is never open', Code.InvalidArgument))).toBe('这条授权不被允许，没有保存。')
    expect(grantErrorText(new ConnectError('busy', Code.Unavailable))).toBe('Amai Hub 现在处理不了，请稍后再试。')
  })
})
