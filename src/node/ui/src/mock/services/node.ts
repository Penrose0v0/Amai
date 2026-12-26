/** Node 自己的服务：状态、窗口跳转、偏好、权限、设备连接、导出与助手面板。 */
import { create, type MessageInitShape } from '@bufbuild/protobuf'
import { Code, ConnectError, type ServiceImpl } from '@connectrpc/connect'
import { type AssistantService as NodeAssistantService, type PanelState, PanelStateSchema } from '@/gen/amai/node/v1/assistant_pb'
import { type DeviceService, JoinError, type JoinState, type JoinStateSchema, JoinStep } from '@/gen/amai/node/v1/devices_pb'
import type { ExportService } from '@/gen/amai/node/v1/export_pb'
import {
  Folder,
  HubPhase,
  InterfaceLanguage,
  IssueAction,
  IssueKind,
  KnownPage,
  LeftoverKind,
  type NodeService,
  OpenAtLogin,
  PermissionKind,
  PermissionState,
  Platform,
  PowerProfile,
  RecordingState,
} from '@/gen/amai/node/v1/node_pb'
import type { AssistantService } from '@/gen/amai/v1/assistant_pb'
import { matchLocale, type Locale } from '@/lib/i18n'
import { Cell } from '../cell'
import { stamp } from '../records'
import { renderIcon } from '../screen'
import { seedApp } from '../seed/apps'
import type { MockWorld } from '../world'
import { pause } from './hub'

const LANGUAGES: Record<Locale, InterfaceLanguage> = { 'zh-Hans': InterfaceLanguage.ZH_HANS, en: InterfaceLanguage.EN, ja: InterfaceLanguage.JA }

export function nodeServices(world: MockWorld) {
  const { store, node } = world
  const mac = world.platform === Platform.MACOS
  const now = world.options.now.getTime()

  // 第一次运行时还没有授权；屏幕录制刚授予时要重新启动才生效。
  const granted = !world.node.value.onboardingRequired
  const permissions = new Map(
    [PermissionKind.SCREEN_RECORDING, PermissionKind.ACCESSIBILITY].map((kind) => [
      kind,
      { kind, state: !mac ? PermissionState.NOT_REQUIRED : granted ? PermissionState.GRANTED : PermissionState.NOT_GRANTED, needsRelaunch: false },
    ]),
  )

  const status = () => {
    const { recording, hub, remote, onboardingRequired, reported } = node.value
    const issues = [
      ...(hub !== HubPhase.UNREACHABLE
        ? []
        : remote
          ? [{ kind: IssueKind.HUB_CONNECTION, actions: [IssueAction.OPEN_DEVICES] }]
          : [{ kind: IssueKind.HUB_PROCESS, actions: [IssueAction.RELAUNCH] }]),
      ...(permissions.get(PermissionKind.SCREEN_RECORDING)?.state === PermissionState.NOT_GRANTED && !onboardingRequired
        ? [{ kind: IssueKind.SCREEN_RECORDING_PERMISSION, actions: [IssueAction.GRANT_SCREEN_RECORDING, IssueAction.RELAUNCH] }]
        : []),
    ]
    return {
      recording: { state: recording, systemBlocked: false },
      hub: { phase: hub, remote, name: remote ? 'Demo Hub' : '', address: remote ? '192.0.2.10:7419' : '', hubVersion: '0.5.0' },
      issues,
      permissions: [...permissions.values()],
      outbox: {
        lastAcceptedTime: stamp(now - 4000),
        ...(hub === HubPhase.CONNECTED ? {} : { pending: 37n, pendingBytes: 1_834_512n, oldestPendingTime: stamp(now - 25 * 60_000) }),
      },
      update: {},
      onboardingRequired,
      platform: world.platform,
      appVersion: '0.6.0',
      deviceId: 'mock-device',
      ...reported,
    }
  }

  // 偏好

  const presets = mac
    ? [
        ['command+shift+space', '⇧⌘Space'],
        ['option+shift+space', '⌥⇧Space'],
        ['control+option+space', '⌃⌥Space'],
      ]
    : [
        ['control+shift+space', 'Ctrl+Shift+Space'],
        ['alt+shift+space', 'Alt+Shift+Space'],
        ['control+alt+space', 'Ctrl+Alt+Space'],
      ]
  const hotKeyPresets = presets.map(([id = '', title = '']) => ({ id, title }))
  let language = LANGUAGES[world.options.locale]
  let chatHotKey = hotKeyPresets[0]!
  let lastExport = world.options.scale === 'empty' ? undefined : now - 7 * 60_000
  const preferences = () => {
    const chosen = Object.entries(LANGUAGES).find(([, value]) => value === language)?.[0]
    return {
      interfaceLanguage: language,
      locale: chosen ?? matchLocale(navigator.language),
      openAtLogin: world.loginItem.state,
      chatHotKey,
      hotKeyPresets,
      hotKeyUnavailable: false,
      memoryFolder: mac ? '~/Library/Application Support/Amai/memory' : 'C:\\Users\\demo\\AppData\\Local\\Amai\\memory',
      dataFolder: mac ? '~/Library/Application Support/Amai' : 'C:\\Users\\demo\\AppData\\Local\\Amai',
      ...(lastExport === undefined ? {} : { lastExportTime: stamp(lastExport) }),
    }
  }

  // 全新的安装没有从旧版本留下的东西；Windows 上从来没有过。
  let leftovers =
    mac && world.options.scale !== 'empty'
      ? [
          { id: 'extracted', kind: LeftoverKind.EXTRACTED, bytes: 48_300_000n },
          { id: 'backup', kind: LeftoverKind.BACKUP, bytes: 1_240_000_000n },
        ]
      : []

  const nodeService: ServiceImpl<typeof NodeService> = {
    getStatus: () => ({ status: status() }),
    async *watchStatus(_, { signal }) {
      for await (const _state of node.watch(signal)) yield { status: status() }
    },
    async *watchNavigation({ window }, { signal }) {
      // 订阅之前的跳转不重放：窗口打开时停在自己上次的地方。
      let first = true
      for await (const target of world.navigation.watch(signal)) {
        if (!first && target?.window === window) yield { destination: target.destination }
        first = false
      }
    },
    setRecording({ recording }) {
      node.set({ ...node.value, recording: recording ? RecordingState.RUNNING : RecordingState.PAUSED })
      return { recording: { state: node.value.recording, systemBlocked: false } }
    },
    getCaptureMetrics() {
      const paused = node.value.recording === RecordingState.PAUSED
      return {
        metrics: {
          captured: 4962n,
          duplicates: 3120n,
          skipped: 214n,
          failures: 0n,
          displays: 2,
          lastCaptureTime: stamp(Date.now() - 6000),
          focusChanges: 402n,
          spoolBytes: 5_400_000n,
          powerProfile: paused ? PowerProfile.PAUSED : PowerProfile.BALANCED,
          intervalSeconds: paused ? 0 : 10,
          pendingRecognitions: 1,
        },
      }
    },
    async retryHubConnection(_, { signal }) {
      node.set({ ...node.value, hub: HubPhase.CONNECTING })
      await pause(600, signal)
      world.setReachable(true)
      return {}
    },
    // 系统的弹窗不等用户回答：先返回还没有授权，用户同意之后状态才变。
    requestPermission({ kind }) {
      setTimeout(() => {
        permissions.set(kind, { kind, state: PermissionState.GRANTED, needsRelaunch: kind === PermissionKind.SCREEN_RECORDING })
        node.set({ ...node.value })
      }, 300)
      return { permission: permissions.get(kind)! }
    },
    openPermissionSettings({ kind }) {
      world.opened.push(`permission:${PermissionKind[kind]}`)
      return {}
    },
    getPreferences: () => ({ preferences: preferences() }),
    updatePreferences(request) {
      language = request.interfaceLanguage ?? language
      if (request.openAtLogin !== undefined) {
        world.loginItem.state = !request.openAtLogin ? OpenAtLogin.OFF : world.loginItem.needsApproval ? OpenAtLogin.REQUIRES_APPROVAL : OpenAtLogin.ON
      }
      chatHotKey = hotKeyPresets.find((preset) => preset.id === request.chatHotKey) ?? chatHotKey
      return { preferences: preferences() }
    },
    getPerceptionSettings: () => ({
      intervalSeconds: 10,
      spoolMaxAgeSeconds: 259_200,
      spoolMaxBytes: 2_147_483_648n,
      excludedApps: ['1Password', 'Bitwarden', ...(mac ? ['Keychain Access', 'org.keepassxc.keepassxc', 'Passwords'] : ['KeePass.exe'])],
    }),
    // 不认识的应用不在结果里：界面自己从标识里取一个名称。
    async getAppInfo({ appIds }) {
      const known = appIds.map(seedApp).filter((app) => app !== undefined)
      return { apps: await Promise.all(known.map(async (app) => ({ appId: app.bundle, name: app.name, iconPng: await renderIcon(app) }))) }
    },
    revealFolder({ folder }) {
      world.opened.push(`folder:${Folder[folder]}`)
      return {}
    },
    openExternal({ target }) {
      world.opened.push(target.case === 'page' ? (KnownPage[target.value] ?? '') : (target.value ?? ''))
      return {}
    },
    installUpdate: () => ({}),
    dismissUpdateFailure: () => ({}),
    finishOnboarding() {
      const relaunching = [...permissions.values()].some((permission) => permission.needsRelaunch)
      node.set({ ...node.value, onboardingRequired: false, recording: RecordingState.RUNNING })
      return { relaunching }
    },
    reopenOnboarding() {
      node.set({ ...node.value, onboardingRequired: true })
      return {}
    },
    relaunch() {
      world.opened.push('relaunch')
      return {}
    },
    listLeftovers: () => ({ items: leftovers }),
    removeLeftovers({ ids }) {
      const failed = leftovers.filter((item) => ids.includes(item.id) && world.lockedLeftovers.has(item.id))
      leftovers = leftovers.filter((item) => !ids.includes(item.id) || failed.includes(item))
      return { failed }
    },
    revealLeftovers() {
      world.opened.push('leftovers')
      return {}
    },
  }

  // 其他设备与其他 Hub

  let network = { managesHub: true, enabled: false, host: '', listening: '', reachableAddresses: ['demo-mac.local:7419', '192.0.2.10:7419'] }
  const join = new Cell<MessageInitShape<typeof JoinStateSchema>>({ step: JoinStep.UNSPECIFIED })
  const step = (next: Partial<Omit<JoinState, '$typeName' | '$unknown'>>) => join.set({ ...join.value, error: JoinError.UNSPECIFIED, ...next })
  let setAside = [{ id: 'set-aside-1', count: 128n, oldestTime: stamp(now - 5 * 86_400_000), newestTime: stamp(now - 3 * 86_400_000), sameHub: true }]

  const deviceService: ServiceImpl<typeof DeviceService> = {
    getNetworkAccess: () => ({ access: network }),
    setNetworkAccess({ enabled, host }) {
      network = { ...network, ...(enabled === undefined ? {} : { enabled, listening: enabled ? '0.0.0.0:7419' : '' }), ...(host === undefined ? {} : { host }) }
      return { access: network }
    },
    dismissPairingRequest: () => ({}),
    locateAgent: ({ principal }) => ({ onAnotherDevice: principal.includes('laptop') }),
    async *watchJoin(_, { signal }) {
      for await (const state of join.watch(signal)) yield { state }
    },
    async startJoin({ address }, { signal }) {
      if (!/^[\w.-]+(:\d+)?$/.test(address)) {
        step({ step: JoinStep.UNSPECIFIED, address, error: JoinError.INVALID_ADDRESS })
        return {}
      }
      step({ step: JoinStep.REQUESTING, address })
      await pause(600, signal)
      if (address.includes('unreachable')) step({ step: JoinStep.UNSPECIFIED, error: JoinError.UNREACHABLE })
      else {
        step({ step: JoinStep.WAITING, hubName: 'Demo Hub' })
        setTimeout(() => {
          if (join.value.step === JoinStep.WAITING) step({ step: JoinStep.CODE, attemptsLeft: 5 })
        }, 1500)
      }
      return {}
    },
    async submitJoinCode({ code }, { signal }) {
      step({ step: JoinStep.CHECKING })
      await pause(500, signal)
      if (code === '482913') step({ step: JoinStep.DONE })
      else step({ step: JoinStep.CODE, error: JoinError.WRONG_CODE, attemptsLeft: (join.value.attemptsLeft ?? 5) - 1 })
      return {}
    },
    cancelJoin() {
      step({ step: JoinStep.UNSPECIFIED })
      return {}
    },
    switchHub({ remote }) {
      node.set({ ...node.value, remote })
      return {}
    },
    changeHubAddress: () => ({}),
    listSetAsideRecords: () => ({ items: setAside }),
    recoverSetAsideRecords({ id }) {
      const recovered = setAside.find((item) => item.id === id)?.count ?? 0n
      setAside = setAside.filter((item) => item.id !== id)
      return { recovered, complete: true }
    },
    discardSetAsideRecords({ id }) {
      setAside = setAside.filter((item) => item.id !== id)
      return {}
    },
  }

  // 导出

  const folder = { id: 'folder-1', path: mac ? '/Users/demo/Documents/Amai export' : 'C:\\Users\\demo\\Documents\\Amai export', reserved: false }
  const exportCounts = () => ({ memories: store.memories.size, activities: store.activities.size, notes: store.notes.size })
  const exportService: ServiceImpl<typeof ExportService> = {
    chooseFolder: () => ({ folder }),
    async exportMarkdown(_, { signal }) {
      await pause(700, signal)
      lastExport = Date.now()
      return { written: 9, unchanged: 0, ...exportCounts() }
    },
    async exportJson(_, { signal }) {
      await pause(700, signal)
      return { fileName: 'amai-export.json', bytes: 842_311n, ...exportCounts() }
    },
    revealExport: () => ({}),
  }

  // 助手

  const panel = new Cell<PanelState>(
    create(PanelStateSchema, {
      visible: true,
      shownCount: 1n,
      focus: { appId: 'com.apple.dt.Xcode', appName: 'Xcode', windowTitle: 'SyncEngine.swift — Lumen', hasSelection: false },
    }),
  )
  const updatePanel = (change: Partial<PanelState>) => panel.set({ ...panel.value, ...change })
  const summary = { appName: 'Xcode', windowTitle: 'SyncEngine.swift — Lumen', includesScreenText: true, recentStateCount: 3, memorySourceCount: 4 }
  interface Message {
    id: string
    role: 'user' | 'assistant'
    text: string
    at: number
  }
  const sessions = new Map<string, { title: string; updatedAt: number; messages: Message[] }>()

  const nodeAssistantService: ServiceImpl<typeof NodeAssistantService> = {
    prepareTurn: () => ({ summary }),
    async *ask({ sessionId, question, regenerate }, { signal }) {
      const session = sessions.get(sessionId) ?? { title: question.slice(0, 40), updatedAt: Date.now(), messages: [] }
      sessions.set(sessionId, session)
      if (regenerate) session.messages.pop()
      else session.messages.push({ id: store.nextId('message'), role: 'user', text: question, at: Date.now() })
      yield { event: { event: { case: 'context', value: summary } } }
      const answer = `**${session.title}**\n\n- SyncEngine.swift\n- \`HybridLogicalClock\`\n`
      for (const part of answer.match(/.{1,6}/gs) ?? []) {
        await pause(40, signal)
        yield { event: { event: { case: 'textDelta', value: part } } }
      }
      const id = store.nextId('message')
      session.messages.push({ id, role: 'assistant', text: answer, at: Date.now() })
      session.updatedAt = Date.now()
      yield { event: { event: { case: 'finished', value: { text: answer, sources: [{ category: 'work', file: 'work.md', section: 'Lumen' }], messageId: id } } } }
    },
    async *watchPanel(_, { signal }) {
      for await (const state of panel.watch(signal)) yield { state }
    },
    setPanelOptions({ pinned, attachScreen }) {
      updatePanel({ ...(pinned === undefined ? {} : { pinned }), ...(attachScreen === undefined ? {} : { attachScreen }) })
      return { state: panel.value }
    },
    closePanel() {
      updatePanel({ visible: false })
      return {}
    },
    openSource: () => ({}),
    openAssistantSettings: () => ({}),
  }

  const assistantService: Partial<ServiceImpl<typeof AssistantService>> = {
    listAssistantSessions: ({ limit }) => ({
      sessions: [...sessions]
        .sort(([, a], [, b]) => b.updatedAt - a.updatedAt)
        .slice(0, limit || 50)
        .map(([id, session]) => ({ id, title: session.title, updateTime: stamp(session.updatedAt) })),
    }),
    getAssistantTranscript({ sessionId }) {
      const session = sessions.get(sessionId)
      if (!session) throw new ConnectError('session not found', Code.NotFound)
      return { messages: session.messages.map(({ id, role, text, at }) => ({ id, role, text, createTime: stamp(at) })) }
    },
    deleteAssistantSession({ sessionId }) {
      sessions.delete(sessionId)
      return {}
    },
    deleteAssistantMessage({ messageId }) {
      for (const session of sessions.values()) session.messages = session.messages.filter((message) => message.id !== messageId)
      return {}
    },
  }

  return { nodeService, deviceService, exportService, nodeAssistantService, assistantService, panel }
}
