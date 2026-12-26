/** 模型设置的取值与名称，以及"会不会把内容发到别处"。记忆模型与助手的模型用同一种设置。 */
import { ModelProvider, ModelSource, SecretName, type MemoryModelSettings } from '@/gen/amai/v1/settings_pb'
import { t } from '@/lib/i18n'

/** 正在编辑的一份设置，字段同契约。 */
export type ModelConfig = Omit<MemoryModelSettings, '$typeName' | '$unknown'>

/** 只有选了来源之后，其余的取值才有意义：契约里没有选的是 UNSPECIFIED。 */
export type ChosenSource = Exclude<ModelSource, ModelSource.UNSPECIFIED>
export type ApiProvider = Exclude<ModelProvider, ModelProvider.UNSPECIFIED>

export const MODEL_SOURCES: readonly ChosenSource[] = [ModelSource.API_KEY, ModelSource.CHATGPT_PLAN, ModelSource.CLAUDE_CODE]
export const API_PROVIDERS: readonly ApiProvider[] = [ModelProvider.ANTHROPIC, ModelProvider.OPENAI]

export const ANTHROPIC_MODEL_EXAMPLE = 'claude-opus-5-5'
export const ANTHROPIC_EFFORTS = ['low', 'medium', 'high', 'xhigh', 'max'] as const
/** 空字符串是不发送这个参数：不是推理模型时服务不接受它。 */
export const OPENAI_EFFORTS = ['', 'minimal', 'low', 'medium', 'high'] as const
export const CLAUDE_CODE_ALIASES = ['opus', 'sonnet', 'haiku'] as const

const RECOMMENDED_CHATGPT_MODEL = 'gpt-6.2-sol'
const OPENAI_HOST = 'api.openai.com'

/** 提交之前去掉粘贴时带上的空白。 */
export function trimmed(config: ModelConfig): ModelConfig {
  return {
    ...config,
    anthropicModel: config.anthropicModel.trim(),
    openaiModel: config.openaiModel.trim(),
    openaiBaseUrl: config.openaiBaseUrl.trim(),
    chatgptModel: config.chatgptModel.trim(),
    claudeCodeModel: config.claudeCodeModel.trim(),
    claudeCodePath: config.claudeCodePath.trim(),
  }
}

/** 还没有选过 ChatGPT 的模型时先填上一个：可用的里面有推荐的用推荐的，否则第一个。 */
export function withChatGPTModel(config: ModelConfig, available: readonly { slug: string }[] = []): ModelConfig {
  if (config.chatgptModel !== '') return config
  const chosen = available.find(({ slug }) => slug === RECOMMENDED_CHATGPT_MODEL) ?? available[0]
  return { ...config, chatgptModel: chosen?.slug ?? '' }
}

export function sourceName(source: ModelSource): string {
  switch (source) {
    case ModelSource.API_KEY:
      return t('API Key 或模型服务（Anthropic / OpenAI 兼容）')
    case ModelSource.CHATGPT_PLAN:
      return t('ChatGPT 订阅')
    case ModelSource.CLAUDE_CODE:
      return t('Claude 订阅（本机 Claude Code）')
    default:
      return t('未选择')
  }
}

export function providerName(provider: ModelProvider): string {
  return provider === ModelProvider.OPENAI ? 'OpenAI' : 'Anthropic'
}

export function apiKeyName(provider: ModelProvider): SecretName {
  return provider === ModelProvider.OPENAI ? SecretName.OPENAI_API_KEY : SecretName.ANTHROPIC_API_KEY
}

/** 内容会发给谁。自己填的地址用主机名称呼。 */
export function serviceName(config: ModelConfig): string {
  switch (config.source) {
    case ModelSource.CHATGPT_PLAN:
      return t('{0}（{1}）', 'OpenAI', 'ChatGPT')
    case ModelSource.CLAUDE_CODE:
      return t('Anthropic（经 Claude Code）')
    default:
      return usesOtherEndpoint(config) ? hostOf(config.openaiBaseUrl) || config.openaiBaseUrl : providerName(config.provider)
  }
}

/**
 * 内容会不会离开 Hub 所在的机器。只有接口地址在本机的服务不会；局域网里的其他机器也算别处。
 * 用于输入时的说明；保存前要不要请用户确认，以 Hub 的结论（DescribeMemoryEngine）为准。
 */
export function sendsDataElsewhere(config: ModelConfig): boolean {
  switch (config.source) {
    case ModelSource.UNSPECIFIED:
      return false
    case ModelSource.API_KEY:
      return config.provider !== ModelProvider.OPENAI || !isOnDeviceAddress(config.openaiBaseUrl)
    default:
      return true
  }
}

/** 自己填的 OpenAI 兼容地址通常不需要 API Key，需要时由那个服务拒绝。 */
export function isApiKeyOptional(config: ModelConfig): boolean {
  return config.source === ModelSource.API_KEY && usesOtherEndpoint(config)
}

function usesOtherEndpoint({ provider, openaiBaseUrl }: ModelConfig): boolean {
  return provider === ModelProvider.OPENAI && openaiBaseUrl.trim() !== '' && hostOf(openaiBaseUrl).toLowerCase() !== OPENAI_HOST
}

/** 当前用的模型，一行。ChatGPT 订阅的写法由官方的界面规范规定。 */
export function modelLabel(config: ModelConfig): string {
  switch (config.source) {
    case ModelSource.API_KEY: {
      const model = config.provider === ModelProvider.OPENAI ? config.openaiModel : config.anthropicModel
      return `API Key · ${serviceName(config)} · ${model || t('未设置模型')}`
    }
    case ModelSource.CHATGPT_PLAN:
      return `Using ChatGPT plan · ${config.chatgptModel || t('未选择模型')}`
    case ModelSource.CLAUDE_CODE:
      return t('Claude 订阅（Claude Code）· {0}', config.claudeCodeModel)
    default:
      return t('未选择')
  }
}

/** 记忆生成会把哪些内容发给选用的服务、哪些不会。确认发送范围时与说明里用同一段。 */
export function privacyNote(service: string): string {
  return t(
    '生成记忆时，Amai 会让 {0} 的模型检索并读取这台 Mac 上保存的屏幕记录：屏幕上的文字、窗口标题与应用名，以及已有的活动记录与记忆，都可能发送给它。\n不会发送：密码、密钥、令牌等凭据，以及密码管理器里的内容。截图只有在「隐私」里允许把图像发给云端模型时才会发送。\n数据按该服务的数据政策处理。云端调用失败时不会改用其他模型，稍后自动重试。随时可以在设置里换成本机的模型服务或关闭记忆生成。',
    service,
  )
}

/** 服务地址是不是这台机器自己。与 Hub 的判断相同：localhost 或回环地址，写在 http(s) 地址里。 */
export function isOnDeviceAddress(address: string): boolean {
  const host = hostOf(address).toLowerCase()
  if (host === 'localhost' || host === '::1') return true
  const parts = host.split('.')
  return parts.length === 4 && parts[0] === '127' && parts.every((part) => /^(0|[1-9]\d{0,2})$/.test(part) && Number(part) <= 255)
}

/** 不用 `URL` 解析：它会把 `127.1` 改写成 `127.0.0.1`，与 Hub 的结论不一致。 */
export function hostOf(address: string): string {
  const [, bracketed, plain] = /^[a-z][a-z\d+.-]*:\/\/(?:[^/?#@]*@)?(?:\[([^\]]*)\]|([^/?#:]*))/i.exec(address.trim()) ?? []
  return bracketed ?? plain ?? ''
}
