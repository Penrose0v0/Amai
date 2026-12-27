/**
 * 授权表的读法，以及新增、修改一条授权时的草稿。规则由 Hub 执行（ADR-0015、ADR-0024）：没有授权就读不到，上限最高 L2。
 * 这里把它们写成用户看得懂的话，并把需要用户单独确认的一步（开放 L2）分出来。
 */
import type { MessageInitShape } from '@bufbuild/protobuf'
import { Code, ConnectError } from '@connectrpc/connect'
import { type PrivacyLevel } from '@/gen/amai/v1/common_pb'
import type { AccessGrant, SetGrantRequestSchema } from '@/gen/amai/v1/privacy_pb'
import { AGENT_PRINCIPAL } from '@/lib/agent'
import { errorText } from '@/lib/errors'
import { formatList } from '@/lib/format'
import { t } from '@/lib/i18n'
import { categoryName, MEMORY_TOPICS, type MemoryTopic } from '@/lib/memory-categories'
import { DEFAULT_CEILING, privacyLevelName } from '@/lib/privacy'

export type Grant = Omit<AccessGrant, '$typeName' | '$unknown'>

// 主体与范围在契约里的写法
/** 以前的内置助手：已经由 Amai Agent 取代，没有程序再以它读取。 */
const FORMER_ASSISTANT = 'assistant'
const EXTERNAL = 'external:'
/** 名称就是启动 `amai-mcp` 时 `--client` 后面的名字。 */
const MCP_CLIENT = 'external:mcp:'
const ENGINE = 'engine'
const ACTIVITY = 'activity'
export const OBSERVATION = 'observation'
const MEMORY = 'memory:'

const TOPIC_SCOPES = MEMORY_TOPICS.map((topic) => MEMORY + topic)

/** 可以授权给外部 Agent 的范围。 */
export const GRANT_SCOPES: readonly string[] = [OBSERVATION, ACTIVITY, ...TOPIC_SCOPES]

/** 不认识的写法为 undefined。 */
export function scopeName(scope: string): string | undefined {
  if (scope === OBSERVATION) return t('感知数据')
  if (scope === ACTIVITY) return t('活动记录')
  if (scope === ENGINE) return t('Amai 的记忆生成')
  return scope.startsWith(MEMORY) && scope !== MEMORY ? t('记忆 · {0}', categoryName(scope.slice(MEMORY.length))) : undefined
}

/** 不认识的范围，以及引擎的整体授权，不在这里改。 */
export function isEditable({ scope }: Grant): boolean {
  return scope !== ENGINE && scopeName(scope) !== undefined
}

/** 记忆的范围对应的主题；其余为 undefined。 */
export function topicOf(scope: string): MemoryTopic | undefined {
  return MEMORY_TOPICS.find((topic) => scope === MEMORY + topic)
}

export function agentName(principal: string): string {
  return principal === AGENT_PRINCIPAL ? 'Amai Agent' : clientName(principal)
}

/** 标识里的名称，也是新增授权时要填的那个。 */
function clientName(principal: string): string {
  return principal.slice(principal.startsWith(MCP_CLIENT) ? MCP_CLIENT.length : EXTERNAL.length)
}

export function agentKind(principal: string): string {
  if (principal === AGENT_PRINCIPAL) return t('助手')
  return principal.startsWith(MCP_CLIENT) ? t('MCP 客户端') : t('外部 Agent')
}

export interface GrantGroups {
  agents: { principal: string; grants: Grant[] }[]
  /** 不属于外部 Agent 的记录。它们的含义不由这一页决定。 */
  others: Grant[]
}

export function groupGrants(grants: readonly Grant[]): GrantGroups {
  const agents = new Map<string, Grant[]>()
  const groups: GrantGroups = { agents: [], others: [] }
  for (const grant of grants) {
    if (grant.principal === FORMER_ASSISTANT) continue
    if (grant.principal.startsWith(EXTERNAL) && grant.principal !== EXTERNAL) agents.set(grant.principal, [...(agents.get(grant.principal) ?? []), grant])
    else groups.others.push(grant)
  }
  groups.agents = [...agents].map(([principal, grants]) => ({ principal, grants }))
  return groups
}

export function grantSummary({ scope, maxLevel, sensitiveConfirmed, allowsImages }: Grant): string {
  const parts = [t('上限 {0}', privacyLevelName(maxLevel))]
  if (sensitiveConfirmed) parts.push(t('已确认开放 L2'))
  // 图像授权只对感知数据有意义。
  if (scope === OBSERVATION) parts.push(allowsImages ? t('允许图像') : t('不含图像'))
  return parts.join(' · ')
}

/** 活动记录与屏幕历史还受类别限制（ADR-0024）。这两个范围都没开放、或六个类别都开放了时没有可说的。 */
export function topicNote(grants: readonly Grant[]): { text: string; isWarning: boolean } | undefined {
  const open = new Set(grants.map(({ scope }) => scope))
  if (!open.has(ACTIVITY) && !open.has(OBSERVATION)) return undefined
  const closed = MEMORY_TOPICS.filter((topic) => !open.has(MEMORY + topic))
  if (closed.length === 0) return undefined
  if (closed.length === MEMORY_TOPICS.length) {
    return { text: t('没有开放任何记忆类别：在活动记录和屏幕历史里，只读得到不涉及个人信息的内容。'), isWarning: true }
  }
  return { text: t('没有开放的类别：{0}。活动记录和屏幕历史里涉及它们的内容也读不到。', formatList(closed.map(categoryName))), isWarning: false }
}

// 草稿

export type AgentKind = 'mcp' | 'other'

export interface GrantDraft {
  /** 正在修改的授权；新增时没有。修改时主体与范围不变。 */
  editing?: Grant
  kind: AgentKind
  name: string
  scope: string
  maxLevel: PrivacyLevel
  allowsImages: boolean
}

/** 新增授权。给出 `principal` 时是为已有的 Agent 再加一个范围：先选它还没有的第一个。 */
export function newDraft(grants: readonly Grant[], principal?: string): GrantDraft {
  const taken = new Set(grants.filter((grant) => grant.principal === principal).map(({ scope }) => scope))
  return {
    kind: principal === undefined || principal.startsWith(MCP_CLIENT) ? 'mcp' : 'other',
    name: principal === undefined ? '' : clientName(principal),
    scope: GRANT_SCOPES.find((scope) => !taken.has(scope)) ?? OBSERVATION,
    maxLevel: DEFAULT_CEILING,
    allowsImages: false,
  }
}

export function editingDraft(grant: Grant): GrantDraft {
  const { principal, scope, maxLevel, allowsImages } = grant
  return { editing: grant, kind: principal.startsWith(MCP_CLIENT) ? 'mcp' : 'other', name: clientName(principal), scope, maxLevel, allowsImages }
}

/** 草稿对应的主体；名称没有填或不合法时为 undefined。 */
export function draftPrincipal({ editing, kind, name }: GrantDraft): string | undefined {
  if (editing) return editing.principal
  // 粘贴进来的可能是完整的标识。
  let text = name.trim().replace(/^external:/, '')
  if (kind === 'mcp') text = text.replace(/^mcp:/, '')
  if (text === '' || /\s/.test(text)) return undefined
  return (kind === 'mcp' ? MCP_CLIENT : EXTERNAL) + text
}

/** 现在还不能保存的原因。 */
export function draftProblem(draft: GrantDraft, grants: readonly Grant[]): string | undefined {
  const principal = draftPrincipal(draft)
  if (principal === undefined) return t('请填写 Agent 的名称，名称里不能有空格。')
  if (!draft.editing && grants.some((grant) => grant.principal === principal && grant.scope === draft.scope)) {
    return t('这个 Agent 在这个范围已经有授权了，请直接修改那一条。')
  }
  return undefined
}

/** 要不要先请用户单独确认：把 L2 开放给外部 Agent，而这条授权还没有为同样或更高的上限确认过。 */
export function needsConfirmation({ editing, maxLevel }: GrantDraft): boolean {
  if (maxLevel <= DEFAULT_CEILING) return false
  return !(editing?.sensitiveConfirmed && editing.maxLevel >= maxLevel)
}

/** 要写入的授权。只在草稿没有问题、该确认的也确认过之后使用。 */
export function grantRequest(draft: GrantDraft): MessageInitShape<typeof SetGrantRequestSchema> {
  return {
    principal: draftPrincipal(draft) ?? '',
    scope: draft.scope,
    maxLevel: draft.maxLevel,
    sensitiveConfirmed: draft.maxLevel > DEFAULT_CEILING,
    allowsImages: draft.allowsImages && draft.scope === OBSERVATION,
  }
}

export function grantErrorText(error: unknown): string {
  return ConnectError.from(error).code === Code.InvalidArgument ? t('这条授权不被允许，没有保存。') : errorText(error)
}
