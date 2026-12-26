import { useQuery } from '@tanstack/react-query'
import { useState } from 'react'
import { FormContent, FormRow, FormSection } from '@/components/form'
import { InlineError } from '@/components/states'
import { Button } from '@/components/ui/button'
import { Switch } from '@/components/ui/choice'
import { Spinner } from '@/components/ui/feedback'
import { Select } from '@/components/ui/menu'
import { ModelAccountService, type ClaudeCodeStatus, type DetectClaudeCodeResponse } from '@/gen/amai/v1/model_accounts_pb'
import { t } from '@/lib/i18n'
import { rpcQuery } from '@/lib/rpc'
import { CLAUDE_CODE_ALIASES, type ModelConfig } from './config'
import { MoreInfo, TextRow } from './form-parts'

interface ClaudeCodeSectionsProps {
  config: ModelConfig
  onChange: (next: Partial<ModelConfig>) => void
}

/** 用 Hub 所在机器上已经登录的 Claude Code。 */
export function ClaudeCodeSections({ config, onChange }: ClaudeCodeSectionsProps) {
  // 检测要启动一次程序：打开时与点「重新检测」时做，不在输入路径的过程中做。
  const [checkedPath, setCheckedPath] = useState(config.claudeCodePath)
  const detection = useQuery({
    ...rpcQuery(ModelAccountService.method.detectClaudeCode, { configuredPath: checkedPath }),
    refetchOnMount: 'always',
  })
  const detectAgain = () => {
    const path = config.claudeCodePath.trim()
    if (path === checkedPath) void detection.refetch()
    else setCheckedPath(path)
  }
  const result = detection.isFetching ? undefined : detection.data?.result
  const guidance = nextStep(result)

  return (
    <>
      <FormSection
        title={t('本机 Claude Code')}
        footer={
          <p>
            {t('仅限个人使用：在本机调用你已登录的 Claude Code，只允许它使用 Amai 提供的记忆工具。')}
            <MoreInfo label={t('详细说明')}>
              {t(
                'Amai 启动 claude -p：关闭它自带的全部工具，只接入 Amai 自己的记忆工具；不加载你的全局配置与插件，也不读取或保存你的登录凭据。Anthropic 未对第三方应用以这种方式调用 Claude Code 作出明确许可，向他人分发包含此功能的版本前需要取得 Anthropic 的书面确认。',
              )}
            </MoreInfo>
          </p>
        }
      >
        <FormRow label={t('状态')}>
          {detection.isFetching ? (
            <>
              <Spinner />
              {t('正在检测…')}
            </>
          ) : detection.isError ? (
            <InlineError error={detection.error} />
          ) : (
            <DetectionStatus result={result} />
          )}
          <Button disabled={detection.isFetching} onClick={detectAgain}>
            {t('重新检测')}
          </Button>
        </FormRow>
        {guidance ? <FormContent className="text-callout text-muted-foreground select-text">{guidance}</FormContent> : null}
        {result?.case === 'status' ? (
          <FormRow label={t('程序')} description={<span className="[overflow-wrap:anywhere] select-text">{result.value.executable}</span>}>
            {`${fileName(result.value.executable)} ${result.value.version}`}
          </FormRow>
        ) : null}
        <TextRow label={t('程序路径')} value={config.claudeCodePath} placeholder={t('留空自动查找')} onChange={(claudeCodePath) => onChange({ claudeCodePath })} />
      </FormSection>
      <ModelSection config={config} onChange={onChange} />
    </>
  )
}

function ModelSection({ config: { claudeCodeModel }, onChange }: ClaudeCodeSectionsProps) {
  const aliases: readonly string[] = CLAUDE_CODE_ALIASES
  const [usesFullId, setUsesFullId] = useState(!aliases.includes(claudeCodeModel))
  const change = (model: string) => onChange({ claudeCodeModel: model })
  return (
    <FormSection footer={t('隐私分类、活动记录与长期记忆都使用这里选择的模型。')}>
      {usesFullId ? (
        <TextRow label={t('模型 ID')} value={claudeCodeModel} placeholder={t('例如 claude-opus-5-5')} onChange={change} />
      ) : (
        <FormRow label={t('模型')}>
          {(control) => (
            <Select
              {...control}
              value={claudeCodeModel}
              onValueChange={change}
              options={(aliases.includes(claudeCodeModel) || claudeCodeModel === '' ? aliases : [...aliases, claudeCodeModel]).map((alias) => ({ value: alias, label: alias }))}
            />
          )}
        </FormRow>
      )}
      <FormRow label={t('使用完整模型 ID')}>{(control) => <Switch {...control} checked={usesFullId} onCheckedChange={setUsesFullId} />}</FormRow>
    </FormSection>
  )
}

type Detection = DetectClaudeCodeResponse['result']

/** 只有用 claude.ai 账号登录时才使用订阅额度；用 API Key 登录的按用量另外计费。 */
function usesSubscription({ loggedIn, authMethod }: ClaudeCodeStatus): boolean {
  return loggedIn && authMethod === 'claude.ai'
}

function DetectionStatus({ result }: { result: Detection | undefined }) {
  if (result?.case !== 'status') return <span className="text-warning">{result?.value?.kind === 'local' ? t('读不出状态') : t('未找到')}</span>
  const status = result.value
  if (usesSubscription(status)) return status.subscriptionType ? t('已用 Claude 订阅登录（{0}）', status.subscriptionType) : t('已用 Claude 订阅登录')
  return <span className="text-warning">{status.loggedIn ? t('未使用订阅登录') : t('尚未登录')}</span>
}

/** Claude Code 还不能用时，用户接下来要做的事。 */
function nextStep(result: Detection | undefined): string | undefined {
  if (result?.case === 'failure') {
    return result.value.kind === 'local'
      ? t('找到了 Claude Code，但读不出它的登录状态。请在终端运行 claude，确认它能正常启动，然后点「重新检测」。')
      : t('没有找到 Claude Code。请先安装 Claude Code 并用 Claude 订阅登录，然后点「重新检测」；装在不常见的位置时，在下面填写 claude 程序的路径。')
  }
  if (result?.case !== 'status' || usesSubscription(result.value)) return undefined
  return result.value.loggedIn
    ? t('Claude Code 当前的登录方式是 {0}，调用不会使用订阅额度。要使用订阅，请在终端运行 claude 并执行 /login。', result.value.authMethod || t('未知'))
    : t('Claude Code 还没有登录。请在终端运行 claude，执行 /login 并完成登录，然后点「重新检测」。')
}

/** Hub 可能在另一种系统上：两种分隔符都认。 */
function fileName(path: string): string {
  return path.split(/[/\\]/).at(-1) ?? path
}
