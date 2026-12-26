/** 记忆模型的名称：当前用的是哪一个，内容会发给谁。 */
import { ModelProvider, ModelSource, type MemoryModelSettings } from '@/gen/amai/v1/settings_pb'
import { t } from '@/lib/i18n'

type Model = Omit<MemoryModelSettings, '$typeName' | '$unknown'>

/** 一行说清楚用的是什么。ChatGPT 订阅的写法由官方的界面规范规定。 */
export function modelLabel(model: Model): string {
  switch (model.source) {
    case ModelSource.API_KEY: {
      const name = model.provider === ModelProvider.OPENAI ? model.openaiModel : model.anthropicModel
      return `API Key · ${serviceName(model)} · ${name || t('未设置模型')}`
    }
    case ModelSource.CHATGPT_PLAN:
      return `Using ChatGPT plan · ${model.chatgptModel || t('未选择模型')}`
    case ModelSource.CLAUDE_CODE:
      return t('Claude 订阅（Claude Code）· {0}', model.claudeCodeModel)
    default:
      return t('未选择')
  }
}

/** 内容会发给谁。自己填的地址用主机名称呼。 */
export function serviceName({ source, provider, openaiBaseUrl }: Model): string {
  if (source === ModelSource.CHATGPT_PLAN) return 'OpenAI（ChatGPT）'
  if (source === ModelSource.CLAUDE_CODE) return t('Anthropic（经 Claude Code）')
  if (provider !== ModelProvider.OPENAI) return 'Anthropic'
  const host = hostOf(openaiBaseUrl)
  return openaiBaseUrl.trim() === '' || host.toLowerCase() === 'api.openai.com' ? 'OpenAI' : host || openaiBaseUrl
}

function hostOf(address: string): string {
  const [, bracketed, plain] = /^[a-z][a-z\d+.-]*:\/\/(?:[^/?#@]*@)?(?:\[([^\]]*)\]|([^/?#:]*))/i.exec(address.trim()) ?? []
  return bracketed ?? plain ?? ''
}
