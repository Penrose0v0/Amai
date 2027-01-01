/** 模型的规则，与 Hub 一致：会不会把内容发到别处、授权用的主体名、还差什么才能用，以及检测与测试的结果。 */
import type { MessageInitShape } from '@bufbuild/protobuf'
import type { DetectClaudeCodeResponseSchema, TestModelConnectionResponseSchema } from '@/gen/amai/v1/model_accounts_pb'
import { ModelProvider, ModelSource, SecretName, type MemoryModelSettings } from '@/gen/amai/v1/settings_pb'

export const DEFAULT_OPENAI_URL = 'https://api.openai.com/v1'

export function isOnDevice(address: string): boolean {
  return /^https?:\/\/(localhost|127(\.\d{1,3}){3}|\[::1\])([:/?#]|$)/i.test(address)
}

/** 没有选模型时为 undefined。 */
export function engineOf(model: MemoryModelSettings | undefined): { cloud: boolean; principalName: string } | undefined {
  if (!model) return undefined
  switch (model.source) {
    case ModelSource.CHATGPT_PLAN:
      return { cloud: true, principalName: `chatgpt-plan:${model.chatgptModel}` }
    case ModelSource.CLAUDE_CODE:
      return { cloud: true, principalName: `claude-code:${model.claudeCodeModel}` }
    case ModelSource.API_KEY:
      if (model.provider !== ModelProvider.OPENAI) return { cloud: true, principalName: `anthropic:${model.anthropicModel}` }
      return isOnDevice(model.openaiBaseUrl) ? { cloud: false, principalName: '' } : { cloud: true, principalName: `openai:${model.openaiModel}` }
    default:
      return undefined
  }
}

/** 选了模型，但现在用不了的原因。 */
export function modelProblem(model: MemoryModelSettings, hasSecret: (name: SecretName) => boolean): { kind: string; detail: string } | undefined {
  switch (model.source) {
    case ModelSource.CHATGPT_PLAN:
      return model.chatgptModel === '' ? { kind: 'missing_model', detail: '' } : undefined
    case ModelSource.CLAUDE_CODE:
      return model.claudeCodePath.includes('missing') ? { kind: 'tool_not_found', detail: model.claudeCodePath } : undefined
    default: {
      const openai = model.provider === ModelProvider.OPENAI
      const needsKey = !openai || model.openaiBaseUrl === '' || model.openaiBaseUrl === DEFAULT_OPENAI_URL
      return needsKey && !hasSecret(openai ? SecretName.OPENAI_API_KEY : SecretName.ANTHROPIC_API_KEY) ? { kind: 'missing_api_key', detail: '' } : undefined
    }
  }
}

/** 名称里带 `missing` 的模型不存在，其余的都连得上。 */
export function connectionResult(model: MemoryModelSettings, hasSecret: (name: SecretName) => boolean): MessageInitShape<typeof TestModelConnectionResponseSchema> {
  const problem = modelProblem(model, hasSecret)
  if (problem) return { result: { case: 'failure', value: problem } }
  const name = model.source === ModelSource.CHATGPT_PLAN ? model.chatgptModel : model.provider === ModelProvider.OPENAI ? model.openaiModel : model.anthropicModel
  if (name === '') return { result: { case: 'failure', value: { kind: 'missing_model' } } }
  if (name.includes('missing')) return { result: { case: 'failure', value: { kind: 'bad_request', statusCode: 404, detail: `The model ${name} does not exist` } } }
  return { result: { case: 'success', value: { model: name, inputTokens: 1234, outputTokens: 3 } } }
}

/** 用填写的路径选择检测的结果：`missing`、`signed-out`、`api-key`、`broken`，其余的都是用订阅登录着。 */
export function claudeCode(path: string): MessageInitShape<typeof DetectClaudeCodeResponseSchema> {
  if (path.includes('missing')) return { result: { case: 'failure', value: { kind: 'tool_not_found', detail: path } } }
  if (path.includes('broken')) return { result: { case: 'failure', value: { kind: 'local' } } }
  const found = { executable: path || '/usr/local/bin/claude', version: '9.9.9' }
  if (path.includes('signed-out')) return { result: { case: 'status', value: { ...found, loggedIn: false } } }
  if (path.includes('api-key')) return { result: { case: 'status', value: { ...found, loggedIn: true, authMethod: 'api_key' } } }
  return { result: { case: 'status', value: { ...found, loggedIn: true, authMethod: 'claude.ai', subscriptionType: 'pro' } } }
}
