/**
 * 浏览器里的模拟 Hub 与 Node：合成内容放在内存里，可以修改与删除，刷新之后恢复原样。只在开发构建里存在。
 *
 * 用查询参数选择看什么：
 *
 * - `lang`（zh-Hans、en、ja）、`platform`（macos、windows）、`theme`（light、dark）：界面的样子；
 * - `region`（例如 GB-u-hc-h23）：系统的地区与时制，缺省按语言的习惯；
 * - `scale`（normal、empty、large）：内容多少；
 * - `delay`（毫秒）：每次调用等多久；`offline=1`：连不上 Hub；`onboarding=1`：第一次运行；`remote=1`：Hub 在另一台设备上；
 * - `agent`（none、local、remote、disabled、connecting、offline、unpaired）：助手用的 Amai Agent 在哪里、怎么样了。
 */
import { Code, ConnectError, createRouterTransport, type Interceptor } from '@connectrpc/connect'
import { AgentService } from '@/gen/amai/node/v1/agent_pb'
import { AssistantService as NodeAssistantService } from '@/gen/amai/node/v1/assistant_pb'
import { DeviceService } from '@/gen/amai/node/v1/devices_pb'
import { ExportService } from '@/gen/amai/node/v1/export_pb'
import { NodeService, RecordingState } from '@/gen/amai/node/v1/node_pb'
import { ActivityService } from '@/gen/amai/v1/activity_pb'
import { AssistantService } from '@/gen/amai/v1/assistant_pb'
import { DeviceControlService } from '@/gen/amai/v1/device_control_pb'
import { EvidenceService } from '@/gen/amai/v1/evidence_pb'
import { MemoryService } from '@/gen/amai/v1/memory_pb'
import { ModelAccountService } from '@/gen/amai/v1/model_accounts_pb'
import { NoteService } from '@/gen/amai/v1/note_pb'
import { ObservationService } from '@/gen/amai/v1/observation_pb'
import { PairingService } from '@/gen/amai/v1/pairing_pb'
import { PeopleService } from '@/gen/amai/v1/people_pb'
import { PrivacyService } from '@/gen/amai/v1/privacy_pb'
import { SettingsService } from '@/gen/amai/v1/settings_pb'
import { StatusService } from '@/gen/amai/v1/status_pb'
import type { Backend } from '@/lib/backend'
import { HUB_UNREACHABLE } from '@/lib/errors'
import { matchLocale } from '@/lib/i18n'
import { setPlatform } from '@/lib/platform'
import { renderScreen } from './screen'
import type { Scale } from './seed'
import { SEED_APPS } from './seed/apps'
import { agentServices } from './services/agent'
import { assistantServices } from './services/assistant'
import { activityService, evidenceService, memoryService, noteService, observationService } from './services/content'
import { hubServices, pause } from './services/hub'
import { nodeServices } from './services/node'
import { peopleService } from './services/people'
import { MockWorld } from './world'

const SCALES: readonly Scale[] = ['normal', 'empty', 'large']

export function createMockBackend(params: URLSearchParams): Backend & { world: MockWorld } {
  const theme = params.get('theme')
  if (theme) document.documentElement.dataset.theme = theme
  const platform = params.get('platform')
  if (platform === 'macos' || platform === 'windows') setPlatform(platform)
  const onboardingRequired = params.has('onboarding')
  const world = new MockWorld({
    locale: matchLocale(params.get('lang') ?? navigator.language),
    region: params.get('region') ?? undefined,
    scale: SCALES.find((scale) => scale === params.get('scale')) ?? 'normal',
    delay: Number(params.get('delay') ?? 0),
    now: new Date(),
    fresh: onboardingRequired,
    agent: params.get('agent'),
  })
  world.node.set({ ...world.node.value, remote: params.has('remote'), onboardingRequired, recording: onboardingRequired ? RecordingState.PAUSED : RecordingState.RUNNING })
  if (params.has('offline')) world.setReachable(false)
  window.amaiMock = world

  const hub = hubServices(world)
  const node = nodeServices(world)
  const agent = agentServices(world, hub)
  const assistant = assistantServices(world)
  const transport = createRouterTransport(
    ({ service }) => {
      service(ObservationService, observationService(world))
      service(EvidenceService, evidenceService(world))
      service(ActivityService, activityService(world))
      service(MemoryService, memoryService(world))
      service(NoteService, noteService(world))
      service(PeopleService, peopleService(world))
      service(PrivacyService, hub.privacyService)
      service(SettingsService, hub.settingsService)
      service(ModelAccountService, hub.modelAccountService)
      service(PairingService, hub.pairingService)
      service(StatusService, hub.statusService)
      service(DeviceControlService, agent.deviceControlService)
      service(AssistantService, assistant.assistantService)
      service(NodeService, node.nodeService)
      service(DeviceService, node.deviceService)
      service(ExportService, node.exportService)
      service(AgentService, agent.agentService)
      service(NodeAssistantService, assistant.nodeAssistantService)
    },
    { transport: { interceptors: [network(world)] } },
  )
  return { world, transport, ...images(world) }
}

/** 等待、断线与指定的失败。变更订阅由 Node 在本机实现，断开 Hub 时它仍然连着。 */
function network(world: MockWorld): Interceptor {
  return (next) => async (request) => {
    if (world.options.delay > 0) await pause(world.options.delay, request.signal)
    const local = request.service.typeName.startsWith('amai.node.') || request.method.name === 'WatchChanges'
    if (!local && !world.reachable) throw new ConnectError(HUB_UNREACHABLE, Code.Unavailable)
    const failure = world.failure(request.method)
    if (failure) throw failure
    const response = await next(request)
    return response.stream ? response : { ...response, message: world.adjusted(request.method, response.message) }
  }
}

/** 同时留着的示意图不超过这么多：几千条记录滚一遍也不会越积越多。 */
const IMAGE_CACHE = 200

const urls = new WeakMap<Blob, string>()

/** 发送过的图片，或回答里写出的：路径以图片的后缀结尾的都有。 */
function assistantImage({ files }: MockWorld['assistant'], query: URLSearchParams): string {
  const data = files.get(query.get('file') ?? '')?.data
  if (data) {
    const url = urls.get(data) ?? URL.createObjectURL(data)
    urls.set(data, url)
    return url
  }
  const path = query.get('path') ?? ''
  if (!/\.(png|jpe?g|gif|webp)$/i.test(path)) return 'data:,'
  const svg = renderScreen(SEED_APPS.xcode, path, [path])
  return `data:image/svg+xml;charset=utf-8,${encodeURIComponent(svg)}`
}

function images({ store, assistant }: MockWorld): Pick<Backend, 'imageUrl' | 'imageFailure'> {
  const cache = new Map<string, string>()
  const observation = (target: string) => store.observations.get(target.split('?')[0] ?? '')
  return {
    imageUrl(target) {
      if (target.startsWith('agent/')) return assistantImage(assistant, new URLSearchParams(target.split('?')[1]))
      const row = observation(target)
      // 打不开的地址：与真的 404 一样触发 `<img>` 的 error。
      if (row?.image !== 'stored') return 'data:,'
      const known = cache.get(row.id)
      if (known) return known
      const svg = renderScreen(
        row.context.app,
        row.context.title,
        row.blocks.map((block) => block.text),
      )
      const url = `data:image/svg+xml;charset=utf-8,${encodeURIComponent(svg)}`
      cache.set(row.id, url)
      if (cache.size > IMAGE_CACHE) cache.delete(cache.keys().next().value!)
      return url
    },
    imageFailure: async (target) => observation(target)?.image ?? null,
  }
}
