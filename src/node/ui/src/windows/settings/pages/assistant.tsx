/** 设置的「助手」：用哪个 Agent、它能读什么、能操作哪些设备，检索用的向量服务、快捷键、权限与对话记录。 */
import { useMutation } from '@tanstack/react-query'
import { useState } from 'react'
import { FormContent, FormPage, FormRow, FormSection } from '@/components/form'
import { InlineError } from '@/components/states'
import { Button } from '@/components/ui/button'
import { Switch } from '@/components/ui/choice'
import { ConfirmDialog } from '@/components/ui/dialog'
import { Select } from '@/components/ui/menu'
import { AssistantService, type DeleteAllConversationsResponse } from '@/gen/amai/node/v1/assistant_pb'
import { NodeService, PermissionKind, PermissionState } from '@/gen/amai/node/v1/node_pb'
import { agentProblemText } from '@/lib/agent'
import { errorText } from '@/lib/errors'
import { useHubSettings, useUpdateHubSettings } from '@/lib/hub-settings'
import { t } from '@/lib/i18n'
import { useNodeStatus } from '@/lib/node-status'
import { useUpdatePreferences } from '@/lib/preferences'
import { rpcMutation } from '@/lib/rpc'
import { useLivePreferences } from '../shared/live-preferences'
import { AgentSetup } from './assistant/agent-setup'
import { DeviceControlSections } from './assistant/device-control'
import { EmbeddingForm } from './assistant/embedding-form'

export default function AssistantSettings() {
  return (
    <FormPage>
      <AgentSetup />
      <DeviceControlSections />
      <EmbeddingForm />
      <ShortcutSection />
      <PrivacySection />
      <AccessibilitySection />
      <HistorySection />
    </FormPage>
  )
}

function ShortcutSection() {
  const { data, error, refetch } = useLivePreferences()
  const update = useUpdatePreferences()
  const { chatHotKey, hotKeyPresets = [], hotKeyUnavailable = false } = data?.preferences ?? {}
  // 配置文件里写了别的组合时照样显示，不悄悄换掉。
  const options = chatHotKey && !hotKeyPresets.some(({ id }) => id === chatHotKey.id) ? [...hotKeyPresets, chatHotKey] : hotKeyPresets
  return (
    <FormSection title={t('快捷键')} footer={t('在任意应用里选中文字后打开对话，可以翻译、润色、解释，或带着这段文字提问。')}>
      <FormRow label={t('打开对话')}>
        {(control) => (
          <Select
            {...control}
            value={(update.isPending ? update.variables.chatHotKey : chatHotKey?.id) ?? ''}
            disabled={!chatHotKey || update.isPending}
            onValueChange={(id) => update.mutate({ chatHotKey: id })}
            options={options.map(({ id, title }) => ({ value: id, label: title }))}
          />
        )}
      </FormRow>
      {chatHotKey && hotKeyUnavailable && !update.isPending ? <Failure text={t('无法注册 {0}：可能已被其他应用占用，请换一个组合。', chatHotKey.title)} /> : null}
      {update.isError ? <Failure text={t('保存配置失败：{0}', errorText(update.error))} /> : null}
      {!data && error ? <Failure text={errorText(error)} onRetry={() => void refetch()} /> : null}
    </FormSection>
  )
}

function PrivacySection() {
  const assistant = useHubSettings().data?.settings?.assistant
  const update = useUpdateHubSettings()
  const checked = (update.isPending ? update.variables.settings.assistant?.screenUserInput : assistant?.screenUserInput) ?? true
  return (
    <FormSection
      title={t('隐私')}
      footer={t('开启时，你输入给助手的内容也会先在本机检查：密钥、令牌一类会被替换，含有密码、验证码等字样的行不会发给模型。屏幕上的文字和检索到的记忆无论这里怎么设置都会检查。')}
    >
      <FormRow label={t('检查我输入的内容')}>
        {(control) => (
          <Switch
            {...control}
            checked={checked}
            disabled={!assistant}
            onCheckedChange={(screenUserInput) => update.mutate({ paths: ['assistant.screen_user_input'], settings: { assistant: { screenUserInput } } })}
          />
        )}
      </FormRow>
      {update.isError ? <Failure text={t('保存配置失败：{0}', errorText(update.error))} /> : null}
    </FormSection>
  )
}

/** 读取选中的文字、替用户点击与输入要用它。不需要这项权限的平台（Windows）整段不显示。 */
function AccessibilitySection() {
  const permission = useNodeStatus()?.permissions.find(({ kind }) => kind === PermissionKind.ACCESSIBILITY)
  const request = useMutation(rpcMutation(NodeService.method.requestPermission))
  if (!permission || permission.state === PermissionState.NOT_REQUIRED) return null
  return (
    <FormSection
      title={t('权限')}
      footer={t('用于读取其他应用的窗口标题和选中的文字，以及在你允许操作这台 Mac 时点击与输入。不监听键盘。没有这项权限时对话仍可使用，但读不到选区。屏幕截图沿用已有的屏幕录制权限和「感知」里的排除名单。')}
    >
      <FormRow label={t('辅助功能')}>
        {permission.state === PermissionState.GRANTED ? (
          <span role="status">{t('已授权')}</span>
        ) : (
          <Button disabled={request.isPending} onClick={() => request.mutate({ kind: PermissionKind.ACCESSIBILITY })}>
            {t('授权…')}
          </Button>
        )}
      </FormRow>
      {request.isError ? <Failure text={errorText(request.error)} /> : null}
    </FormSection>
  )
}

function HistorySection() {
  const [confirming, setConfirming] = useState(false)
  const remove = useMutation(rpcMutation(AssistantService.method.deleteAllConversations))
  return (
    <FormSection
      footer={t('对话记录保存在 Amai Agent 所在的机器上，包含你的提问、助手的回答和引用的记忆来源，不保存截图和屏幕文字。它不是个人记忆的一部分。')}
    >
      <FormRow label={t('对话记录')} description={<span role="status">{remove.data ? deletionResult(remove.data) : null}</span>}>
        <Button
          variant="destructive"
          onClick={() => {
            remove.reset()
            setConfirming(true)
          }}
        >
          {t('全部删除…')}
        </Button>
      </FormRow>
      <ConfirmDialog
        open={confirming}
        onOpenChange={setConfirming}
        title={t('删除全部对话记录？')}
        description={t('包括以前的内置助手留下的对话。此操作无法撤销。')}
        confirmLabel={t('删除')}
        destructive
        pending={remove.isPending}
        error={remove.isError ? errorText(remove.error) : undefined}
        onConfirm={() => remove.mutate({}, { onSuccess: () => setConfirming(false) })}
      />
    </FormSection>
  )
}

function deletionResult({ left, problem }: DeleteAllConversationsResponse): string {
  if (problem) return agentProblemText(problem)
  return left === 0 ? t('已删除') : t('有 {0} 段对话没有删除：正在执行，或连接断开了。', left)
}

function Failure({ text, onRetry }: { text: string; onRetry?: () => void }) {
  return (
    <FormContent>
      <InlineError error={text} onRetry={onRetry} />
    </FormContent>
  )
}
