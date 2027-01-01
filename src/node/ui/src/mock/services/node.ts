/** Node 自己的服务：状态、窗口跳转、偏好、权限与导出。助手面板在 assistant.ts，设备连接在 devices.ts。 */
import { Code, ConnectError, type ServiceImpl } from '@connectrpc/connect'
import { ExportConflictReason, type ExportService } from '@/gen/amai/node/v1/export_pb'
import {
  DeviceControlState,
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
  SettingsPage,
} from '@/gen/amai/node/v1/node_pb'
import { HUB_UNREACHABLE } from '@/lib/errors'
import { matchLocale, type Locale } from '@/lib/i18n'
import { stamp } from '../records'
import { renderIcon } from '../screen'
import { seedApp } from '../seed/apps'
import type { MockWorld } from '../world'
import { deviceServices } from './devices'
import { pause } from './hub'

const LANGUAGES: Record<Locale, InterfaceLanguage> = { 'zh-Hans': InterfaceLanguage.ZH_HANS, en: InterfaceLanguage.EN, ja: InterfaceLanguage.JA }

export function nodeServices(world: MockWorld) {
  const { store, node } = world
  const mac = world.platform === Platform.MACOS
  const now = world.options.now.getTime()
  const devices = deviceServices(world)

  // 第一次运行时还没有授权；屏幕录制刚授予时要重新启动才生效。
  const granted = !world.node.value.onboardingRequired
  const permissions = new Map(
    [PermissionKind.SCREEN_RECORDING, PermissionKind.ACCESSIBILITY].map((kind) => [
      kind,
      { kind, state: !mac ? PermissionState.NOT_REQUIRED : granted ? PermissionState.GRANTED : PermissionState.NOT_GRANTED, needsRelaunch: false },
    ]),
  )

  const status = () => {
    const { recording, hub, remote, onboardingRequired, deviceControl, reported } = node.value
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
      hub: { phase: hub, remote, ...devices.remoteHub(), hubVersion: '0.5.0' },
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
      deviceControl,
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
    const locale = Object.entries(LANGUAGES).find(([, value]) => value === language)?.[0] ?? matchLocale(navigator.language)
    return {
      interfaceLanguage: language,
      locale,
      formatLocale: world.options.region ? `${locale}-${world.options.region}` : locale,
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
    setDeviceControl({ allowed }) {
      const become = (state: DeviceControlState) => node.set({ ...node.value, deviceControl: { allowed, state } })
      become(allowed ? DeviceControlState.CONNECTING : DeviceControlState.UNSPECIFIED)
      setTimeout(() => {
        if (node.value.deviceControl.state === DeviceControlState.CONNECTING) become(DeviceControlState.READY)
      }, 300)
      return { deviceControl: node.value.deviceControl }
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
    openLoginItemSettings() {
      world.opened.push('login items')
      return {}
    },
    getPerceptionSettings: () => ({
      intervalSeconds: 10,
      spoolMaxAgeSeconds: 259_200,
      spoolMaxBytes: 2_147_483_648n,
      excludedApps: ['1Password', 'Bitwarden', ...(mac ? ['Keychain Access', 'org.keepassxc.keepassxc', 'Passwords'] : ['KeePass.exe'])],
      excludesPrivateWindows: true,
      excludedWindows: [{ titleContains: 'Payroll' }],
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
    openSettings({ page }) {
      world.opened.push(`settings:${SettingsPage[page]}`)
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
      world.opened.push('onboarding')
      return {}
    },
    relaunch() {
      devices.relaunch()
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

  // 导出

  const { exports } = world
  const folder = { id: 'folder-1', path: mac ? '/Users/demo/Documents/Amai export' : 'C:\\Users\\demo\\Documents\\Amai export' }
  const EXPORTED_FILES = 9
  let exportedBefore = false
  const exportCounts = () => ({ memories: store.memories.size, activities: store.activities.size, notes: store.notes.size })
  const writing = async (signal: AbortSignal) => {
    await pause(500, signal)
    if (exports.choice === 'reserved') throw new ConnectError('the folder is used by the automatic export', Code.FailedPrecondition)
    // 选文件夹、写文件在这台设备上，内容要从 Hub 读：Node 把读不到的原因原样交给界面。
    if (!world.reachable) throw new ConnectError(HUB_UNREACHABLE, Code.Unavailable)
    if (exports.failing) throw new ConnectError('the export could not be written: storage full', Code.Internal)
  }
  const exportService: ServiceImpl<typeof ExportService> = {
    async chooseFolder(_, { signal }) {
      // 系统的选择框要由人来点，页面在这之前早已把菜单收好、把焦点还给了按钮。
      await pause(150, signal)
      return exports.choice === 'cancel' ? {} : { folder: { ...folder, reserved: exports.choice === 'reserved' } }
    },
    async exportMarkdown({ replace }, { signal }) {
      await writing(signal)
      lastExport = Date.now()
      // 读不出来的文件不会被替换：没有办法先另存它。
      const agreed = exports.conflicts.filter(({ path, reason }) => replace.includes(path) && reason !== ExportConflictReason.UNREADABLE)
      exports.conflicts = exports.conflicts.filter((conflict) => !agreed.includes(conflict))
      const settled = EXPORTED_FILES - exports.conflicts.length
      const written = exportedBefore ? agreed.length : settled
      exportedBefore = true
      return {
        written,
        unchanged: settled - written,
        conflicts: exports.conflicts.map((conflict) => ({ ...conflict, pendingPath: `.conflicts/${conflict.path}` })),
        replaced: agreed.map(({ path }) => ({ path, userCopyPath: `.conflicts/${path.replace(/^.*\//, '').replace('.md', '')}.user-20261204-180000.md` })),
        suppressedBlocks: exports.suppressed,
        ...exportCounts(),
      }
    },
    async exportJson(_, { signal }) {
      await writing(signal)
      return { fileName: 'amai-memory-20261204-180000.json', bytes: 842_311n, ...exportCounts() }
    },
    revealExport({ path }) {
      exports.revealed.push(path)
      return {}
    },
  }

  return { nodeService, deviceService: devices.deviceService, exportService }
}
