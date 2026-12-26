/** Hub 的管理面：授权与保留期限、设置与密钥、模型账号、配对与设备、运行状态。 */
import { clone, create } from '@bufbuild/protobuf'
import { Code, ConnectError, type ServiceImpl } from '@connectrpc/connect'
import { Platform } from '@/gen/amai/node/v1/node_pb'
import { PrivacyLevel } from '@/gen/amai/v1/common_pb'
import type { ModelAccountService } from '@/gen/amai/v1/model_accounts_pb'
import { type PairingService, PairingState } from '@/gen/amai/v1/pairing_pb'
import type { PrivacyService } from '@/gen/amai/v1/privacy_pb'
import {
  AssistantReadiness,
  EmbeddingReadiness,
  type HostSettings,
  HostSettingsSchema,
  type MemoryModelSettings,
  ModelProvider,
  ModelSource,
  SecretName,
  type SettingsService,
} from '@/gen/amai/v1/settings_pb'
import { ChangeKind, MemoryEngineReadiness, type StatusService } from '@/gen/amai/v1/status_pb'
import { stamp } from '../records'
import type { MockWorld } from '../world'

const HOUR = 3_600_000

export function hubServices(world: MockWorld) {
  const { store } = world
  const now = world.options.now.getTime()

  // 设置

  let version = 7n
  let settings = create(HostSettingsSchema, {
    memoryModel: {
      source: ModelSource.CHATGPT_PLAN,
      provider: ModelProvider.ANTHROPIC,
      anthropicModel: 'example-large',
      openaiModel: 'example-large',
      chatgptModel: 'example-large',
      claudeCodeModel: 'example-large',
    },
    memoryLanguage: world.options.locale,
    primaryTimeZone: Intl.DateTimeFormat().resolvedOptions().timeZone,
    storesImages: true,
    imageRetentionDays: 10,
    memoryGenerationEnabled: true,
    confirmedCloudEngine: 'chatgpt:example-large',
    initialBackfillHours: 24,
    cloudEngineImages: false,
    assistant: { model: { source: ModelSource.CHATGPT_PLAN, provider: ModelProvider.ANTHROPIC, chatgptModel: 'example-large' }, cloudAcknowledged: true, screenUserInput: true },
    backup: {
      enabled: true,
      keep: 7,
      intervalHours: 24,
      directory: world.platform === Platform.WINDOWS ? 'C:\\Users\\demo\\AppData\\Local\\Amai\\backups' : '/Users/demo/Library/Application Support/Amai/backups',
    },
    embedding: {},
  })
  const secrets = new Map<SecretName, string>()
  const account = { signedIn: true, email: 'demo@example.com', planUsageGranted: true, needsWelcome: false }

  /** 选用的模型会不会把内容发到别处，以及它在授权表里的名字。 */
  const engineOf = (model: MemoryModelSettings | undefined) => {
    if (!model) return undefined
    switch (model.source) {
      case ModelSource.CHATGPT_PLAN:
        return { cloud: true, principalName: `chatgpt:${model.chatgptModel}` }
      case ModelSource.CLAUDE_CODE:
        return { cloud: true, principalName: `claude-code:${model.claudeCodeModel}` }
      case ModelSource.API_KEY: {
        if (model.provider === ModelProvider.ANTHROPIC) return { cloud: true, principalName: `anthropic:${model.anthropicModel}` }
        const local = /^https?:\/\/(localhost|127\.0\.0\.1|\[::1\])/.test(model.openaiBaseUrl)
        return { cloud: !local, principalName: local ? '' : `openai:${model.openaiModel}` }
      }
      default:
        return undefined
    }
  }
  const memoryEngine = () => {
    const engine = engineOf(settings.memoryModel)
    return engine ? { ...engine, confirmed: !engine.cloud || settings.confirmedCloudEngine === engine.principalName } : undefined
  }
  const assistantStatus = () => {
    if (world.assistant.problem) return world.assistant.problem
    const engine = engineOf(settings.assistant?.model)
    if (!engine) return { readiness: AssistantReadiness.NO_MODEL }
    return { readiness: engine.cloud && !settings.assistant?.cloudAcknowledged ? AssistantReadiness.CLOUD_NOT_ACKNOWLEDGED : AssistantReadiness.READY }
  }
  const embeddingStatus = () => {
    const { baseUrl = '', confirmedRemote = '' } = settings.embedding ?? {}
    if (baseUrl === '') return { readiness: EmbeddingReadiness.NOT_CONFIGURED, remote: false }
    const remote = !/^https?:\/\/(localhost|127\.0\.0\.1|\[::1\])/.test(baseUrl)
    return { readiness: remote && confirmedRemote !== baseUrl ? EmbeddingReadiness.REMOTE_NOT_CONFIRMED : EmbeddingReadiness.READY, remote }
  }
  const settingsResponse = () => {
    const engine = memoryEngine()
    return {
      settings,
      version,
      updateTime: stamp(now),
      ...(engine ? { memoryEngine: engine } : {}),
      assistantStatus: assistantStatus(),
      embeddingStatus: embeddingStatus(),
    }
  }
  const settingsChanged = () => {
    version += 1n
    store.changed([ChangeKind.SETTINGS, ''])
  }
  const mask = (value: string) => `••••${value.slice(-4)}`

  const settingsService: ServiceImpl<typeof SettingsService> = {
    getSettings: () => settingsResponse(),
    updateSettings({ settings: next, updateMask, expectedVersion }) {
      if (expectedVersion !== 0n && expectedVersion !== version) throw new ConnectError('settings changed since they were read', Code.Aborted)
      if (!next || !updateMask) throw new ConnectError('nothing to update', Code.InvalidArgument)
      const updated = clone(HostSettingsSchema, settings)
      for (const path of updateMask.paths) copyPath(next, updated, path)
      settings = updated
      settingsChanged()
      return settingsResponse()
    },
    listSecrets: () => ({
      secrets: [SecretName.ANTHROPIC_API_KEY, SecretName.OPENAI_API_KEY, SecretName.EMBEDDING_API_KEY].map((name) => {
        const value = secrets.get(name)
        return { name, isSet: value !== undefined, masked: value === undefined ? '' : mask(value) }
      }),
    }),
    setSecret({ name, value }) {
      if (value.trim() === '') throw new ConnectError('the secret is empty', Code.InvalidArgument)
      secrets.set(name, value.trim())
      settingsChanged()
      return { secret: { name, isSet: true, masked: mask(value.trim()) } }
    },
    deleteSecret({ name }) {
      secrets.delete(name)
      settingsChanged()
      return {}
    },
  }

  const modelAccountService: ServiceImpl<typeof ModelAccountService> = {
    getChatGPTAccount: () => ({ account, manageUsageUrl: 'https://example.com/usage' }),
    async *signInChatGPT(_, { signal }) {
      yield { event: { case: 'authorizeUrl', value: 'https://example.com/authorize' } }
      await pause(1500, signal)
      Object.assign(account, { signedIn: true, email: 'demo@example.com', planUsageGranted: true, needsWelcome: true })
      yield { event: { case: 'account', value: account } }
    },
    signOutChatGPT() {
      Object.assign(account, { signedIn: false, email: '', planUsageGranted: false, needsWelcome: false })
      return { revoked: true, account }
    },
    listChatGPTModels: () => ({
      models: [
        { slug: 'example-large', displayName: 'Example Large' },
        { slug: 'example-mini', displayName: 'Example Mini' },
      ],
    }),
    markChatGPTWelcomed() {
      account.needsWelcome = false
      return { account }
    },
    detectClaudeCode: ({ configuredPath }) =>
      configuredPath.includes('missing')
        ? { result: { case: 'failure', value: { kind: 'tool_not_found', detail: configuredPath } } }
        : { result: { case: 'status', value: { executable: '/usr/local/bin/claude', version: '9.9.9', loggedIn: true, authMethod: 'claude.ai', subscriptionType: 'pro' } } },
    async testModelConnection({ model }, { signal }) {
      await pause(800, signal)
      const name = model?.anthropicModel ?? model?.openaiModel ?? ''
      return name.includes('missing')
        ? { result: { case: 'failure', value: { kind: 'missing_model', statusCode: 404, detail: name } } }
        : { result: { case: 'success', value: { model: name || 'example-large', inputTokens: 12, outputTokens: 3 } } }
    },
    describeMemoryEngine({ model }) {
      const engine = engineOf(model)
      return engine ? { engine: { ...engine, confirmed: false } } : {}
    },
  }

  // 授权与保留期限

  const grants = new Map<string, { principal: string; scope: string; maxLevel: PrivacyLevel; sensitiveConfirmed: boolean; allowsImages: boolean }>()
  const grant = (principal: string, scope: string, maxLevel: PrivacyLevel, sensitiveConfirmed = false, allowsImages = false) =>
    grants.set(`${principal}\n${scope}`, { principal, scope, maxLevel, sensitiveConfirmed, allowsImages })
  for (const scope of ['observation', 'activity', 'memory:general', 'memory:work', 'memory:goals', 'memory:social']) grant('assistant', scope, PrivacyLevel.L1)
  if (world.options.scale !== 'empty') {
    for (const scope of ['activity', 'memory:general', 'memory:work']) grant('external:claude-code', scope, PrivacyLevel.L1)
    grant('external:mcp:claude-desktop', 'observation', PrivacyLevel.L1, false, true)
    grant('external:mcp:claude-desktop', 'activity', PrivacyLevel.L0)
    grant('external:notes-sync', 'memory:work', PrivacyLevel.L2, true)
    grant('engine:chatgpt:example-large', 'engine', PrivacyLevel.L3)
  }

  const privacyService: ServiceImpl<typeof PrivacyService> = {
    listGrants: () => ({ grants: [...grants.values()].sort((a, b) => (a.principal + a.scope < b.principal + b.scope ? -1 : 1)) }),
    setGrant({ principal, scope, maxLevel, sensitiveConfirmed, allowsImages }) {
      if (principal !== 'assistant' && !/^external:.+/.test(principal)) throw new ConnectError('unknown principal', Code.InvalidArgument)
      if (maxLevel < PrivacyLevel.L0 || maxLevel > PrivacyLevel.L2) throw new ConnectError('this level cannot be granted', Code.InvalidArgument)
      if (maxLevel === PrivacyLevel.L2 && !sensitiveConfirmed) throw new ConnectError('granting L2 needs a confirmation', Code.InvalidArgument)
      grant(principal, scope, maxLevel, sensitiveConfirmed, allowsImages)
      store.changed([ChangeKind.GRANT, principal])
      return {}
    },
    removeGrant({ principal, scope }) {
      grants.delete(`${principal}\n${scope}`)
      store.changed([ChangeKind.GRANT, principal])
      return {}
    },
    getStatistics() {
      const observations = [...store.observations.values()]
      const blocks = [...store.blocks.values()]
      const levels = [PrivacyLevel.L0, PrivacyLevel.L1, PrivacyLevel.L2, PrivacyLevel.L3, PrivacyLevel.L4]
      const bytes = blocks.reduce((total, block) => total + new TextEncoder().encode(block.text).length, 0)
      const images = observations.filter((row) => row.image === 'stored').length
      const times = observations.map((row) => row.time)
      const unclassified = (kind: 'activity' | 'memory', ids: Iterable<string>) => [...ids].filter((id) => store.derivedLevel({ kind, id }) === PrivacyLevel.UNSPECIFIED).length
      return {
        captures: observations.length + 3,
        skippedCaptures: 3,
        observations: observations.length,
        observationsWithText: observations.filter((row) => row.blocks.length > 0).length,
        observationsWithAx: observations.filter((row) => row.axBlocks.length > 0).length,
        contexts: store.contexts.size,
        contents: observations.length,
        axContents: observations.filter((row) => row.axBlocks.length > 0).length,
        blocks: blocks.length,
        blockBytes: BigInt(bytes),
        unclassifiedBlocks: blocks.filter((block) => block.level === PrivacyLevel.UNSPECIFIED).length,
        blocksByLevel: levels.map((level) => blocks.filter((block) => block.level === level).length),
        images,
        imageBytes: BigInt(images * 84_000),
        observationsWithImage: images,
        withheldImages: observations.filter((row) => row.image === 'withheld').length,
        expiredImages: observations.filter((row) => row.image === 'expired').length,
        fileBytes: BigInt(bytes + images * 84_000),
        ...(times.length > 0 ? { earliest: stamp(Math.min(...times)), latest: stamp(Math.max(...times)) } : {}),
        activities: store.activities.size,
        memories: store.memories.size,
        notes: store.notes.size,
        people: store.people.size,
        unclassifiedActivities: unclassified('activity', store.activities.keys()),
        unclassifiedMemories: unclassified('memory', store.memories.keys()),
      }
    },
    // 与设置里的是同一份，只是换了个入口。
    getRetention() {
      const { textRetentionDays, storesImages, imageRetentionDays } = settings
      return {
        ...(textRetentionDays === undefined ? {} : { textRetentionDays }),
        ...(imageRetentionDays === undefined ? {} : { imageRetentionDays }),
        storesImages,
        settingsVersion: version,
      }
    },
    setRetention({ textRetentionDays, settingsVersion }) {
      if (settingsVersion !== version) throw new ConnectError('settings changed since they were read', Code.Aborted)
      settings = clone(HostSettingsSchema, settings)
      if (textRetentionDays === undefined) delete settings.textRetentionDays
      else settings.textRetentionDays = textRetentionDays
      settingsChanged()
      return { settingsVersion: version }
    },
    syncAssistantGrants({ ceilings, onlyIfUnset }) {
      if (onlyIfUnset && [...grants.values()].some((row) => row.principal === 'assistant')) return { applied: false }
      for (const [key, row] of grants) if (row.principal === 'assistant') grants.delete(key)
      for (const { scope, maxLevel } of ceilings) grant('assistant', scope, maxLevel, maxLevel === PrivacyLevel.L2)
      store.changed([ChangeKind.GRANT, 'assistant'])
      return { applied: true }
    },
  }

  // 设备与配对

  const devices = [
    { id: 'mock-device', name: 'Demo Mac', platform: 'macos', roles: ['node', 'admin'], pairedAt: stamp(now - 60 * 24 * HOUR), lastSeenAt: stamp(now), isCaller: true, isHub: true, revokedAt: undefined as ReturnType<typeof stamp> | undefined },
    { id: 'mock-laptop', name: 'Demo Laptop', platform: 'windows', roles: ['node'], pairedAt: stamp(now - 12 * 24 * HOUR), lastSeenAt: stamp(now - 3 * HOUR), isCaller: false, isHub: false, revokedAt: undefined as ReturnType<typeof stamp> | undefined },
  ]
  const requests = [
    { requestId: 'mock-request', deviceName: 'Demo Tablet', platform: 'windows', state: PairingState.PENDING, requestedAt: stamp(now - 20_000), expiresAt: stamp(now + 280_000) },
  ]
  const pairingRequest = (id: string) => {
    const request = requests.find((row) => row.requestId === id)
    if (request?.state !== PairingState.PENDING) throw new ConnectError('pairing request not found', Code.NotFound)
    return request
  }
  const deviceRow = ({ revokedAt, ...device }: (typeof devices)[number]) => ({ ...device, ...(revokedAt ? { revokedAt } : {}) })

  const pairingService: Partial<ServiceImpl<typeof PairingService>> = {
    listPairingRequests: () => ({ requests }),
    approvePairingRequest({ requestId }) {
      pairingRequest(requestId).state = PairingState.APPROVED
      store.changed([ChangeKind.DEVICE, requestId])
      return { code: '482913', expiresInSeconds: 120 }
    },
    denyPairingRequest({ requestId }) {
      pairingRequest(requestId).state = PairingState.DENIED
      store.changed([ChangeKind.DEVICE, requestId])
      return {}
    },
    listDevices: () => ({ devices: devices.map(deviceRow) }),
    revokeDevice({ deviceId }) {
      const device = devices.find((row) => row.id === deviceId)
      if (!device) throw new ConnectError('device not found', Code.NotFound)
      const alreadyRevoked = device.revokedAt !== undefined
      device.revokedAt ??= stamp(Date.now())
      store.changed([ChangeKind.DEVICE, deviceId])
      return { alreadyRevoked }
    },
  }

  // 运行状态

  const statusService: Partial<ServiceImpl<typeof StatusService>> = {
    getStatus() {
      const engine = memoryEngine()
      const readiness = !engine ? MemoryEngineReadiness.NOT_CONFIGURED : engine.confirmed ? MemoryEngineReadiness.READY : MemoryEngineReadiness.CLOUD_NOT_CONFIRMED
      const pendingBlocks = [...store.blocks.values()].filter((block) => block.level === PrivacyLevel.UNSPECIFIED).length
      return {
        memoryGeneration: {
          enabled: settings.memoryGenerationEnabled,
          running: false,
          processedUntil: stamp(now - HOUR),
          pendingRegenerations: 0,
          lastRunStatus: 'completed',
          lastRunFinishTime: stamp(now - 0.7 * HOUR),
          lastRunTime: stamp(now - 0.75 * HOUR),
          engineReadiness: readiness,
          agentRuns: 12,
        },
        privacyClassification: { pendingBlocks, classifiedBlocks: store.blocks.size - pendingBlocks },
        devices: devices.map((device) => ({
          deviceId: device.id,
          name: device.name,
          platform: device.platform,
          roles: device.roles,
          lastSeenTime: device.lastSeenAt,
          revoked: device.revokedAt !== undefined,
        })),
        settingsVersion: version,
        hostTime: stamp(Date.now()),
      }
    },
    async *watchChanges(_, { signal }) {
      // 与 Node 一样：界面的订阅先得到"整体重读"，之后只给出变了什么。
      let cursor = 0
      for await (const batch of store.changes.watch(signal)) {
        cursor += 1
        yield {
          changes: batch.changes.map(({ kind, id, deleted }, index) => ({ seq: BigInt(cursor * 100 + index), kind, id, deleted })),
          nextCursor: String(cursor),
          resetRequired: cursor === 1 || batch.resetRequired,
        }
      }
    },
  }

  return { settingsService, modelAccountService, privacyService, pairingService, statusService }
}

/** 按 FieldMask 的一条路径（`assistant.cloud_acknowledged`）把值抄过去。未设置的 optional 字段是"清除"。 */
function copyPath(from: HostSettings, to: HostSettings, path: string): void {
  const names = path.split('.').map((name) => name.replace(/_([a-z])/g, (_, letter: string) => letter.toUpperCase()))
  let source = from as unknown as Record<string, unknown>
  let target = to as unknown as Record<string, unknown>
  for (const name of names.slice(0, -1)) {
    source = (source[name] ?? {}) as Record<string, unknown>
    target = (target[name] ??= {}) as Record<string, unknown>
  }
  const last = names.at(-1)!
  if (source[last] === undefined) delete target[last]
  else target[last] = source[last]
}

export async function pause(milliseconds: number, signal: AbortSignal): Promise<void> {
  await new Promise<void>((resolve, reject) => {
    const timer = setTimeout(resolve, milliseconds)
    signal.addEventListener('abort', () => {
      clearTimeout(timer)
      reject(new ConnectError('canceled', Code.Canceled))
    })
  })
}
