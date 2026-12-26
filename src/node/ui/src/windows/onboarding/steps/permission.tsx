import { useMutation } from '@tanstack/react-query'
import { CircleAlert, CircleCheck, CircleDashed } from 'lucide-react'
import { FormContent, FormRow, FormSection } from '@/components/form'
import { InlineError } from '@/components/states'
import { Button } from '@/components/ui/button'
import { NodeService, PermissionKind, PermissionState, type Permission } from '@/gen/amai/node/v1/node_pb'
import { t } from '@/lib/i18n'
import { rpcMutation } from '@/lib/rpc'
import { cn } from '@/lib/utils'
import { StepPage } from '../step-page'

/** 屏幕录制是必需的，辅助功能可选。在系统设置里授权之后，这里的状态自己更新。 */
export function PermissionStep({ permissions }: { permissions: readonly Permission[] }) {
  const screenRecording = permissions.find(({ kind }) => kind === PermissionKind.SCREEN_RECORDING)
  const accessibility = permissions.find(({ kind }) => kind === PermissionKind.ACCESSIBILITY)
  return (
    <StepPage title={t('权限')} subtitle={t('Amai 需要屏幕录制权限才能看到屏幕上的内容。两项权限都可以随时在系统设置中撤销。')}>
      {screenRecording ? (
        <FormSection title={t('必需')} footer={<p>{screenRecordingNote(screenRecording)}</p>}>
          <PermissionRow name={t('屏幕录制')} permission={screenRecording} required />
        </FormSection>
      ) : null}
      {accessibility ? (
        <FormSection
          title={t('可选')}
          footer={
            <p>
              {t(
                '有了它，Amai 可以直接读取窗口里的文字（例如网页的标题、地址和正文），记录更完整；助手也用它读取你选中的文字。没有它，Amai 只靠识别屏幕画面上的文字，照常可以记录。',
              )}
            </p>
          }
        >
          <PermissionRow name={t('辅助功能')} permission={accessibility} />
        </FormSection>
      ) : null}
    </StepPage>
  )
}

function screenRecordingNote({ state, needsRelaunch }: Permission): string {
  if (state !== PermissionState.GRANTED) {
    return t(
      '点「授权」后，在系统设置的「屏幕与系统音频录制」里打开 Amai 的开关，再回到这里。系统可能提示需要重新打开 Amai，可以选择「稍后」，完成设置时 Amai 会自动重新启动。',
    )
  }
  return needsRelaunch ? t('已经授权，完成设置时 Amai 会重新启动一次。') : t('已经可以记录。')
}

function PermissionRow({ name, permission: { kind, state }, required = false }: { name: string; permission: Permission; required?: boolean }) {
  const request = useMutation(rpcMutation(NodeService.method.requestPermission))
  const open = useMutation(rpcMutation(NodeService.method.openPermissionSettings))
  const granted = state === PermissionState.GRANTED
  const Icon = granted ? CircleCheck : required ? CircleAlert : CircleDashed
  const error = granted ? null : (request.error ?? open.error)
  return (
    <>
      <FormRow
        label={
          <span className="flex items-center gap-2">
            <Icon className={cn('icon-18 shrink-0', granted ? 'text-success' : required ? 'text-warning' : 'text-muted-foreground')} aria-hidden />
            {name}
          </span>
        }
      >
        {/* 一直留着这个位置：授权之后读屏软件会念出来。 */}
        <span role="status">{granted ? t('已授权') : null}</span>
        {granted ? null : (
          <>
            <Button variant={required ? 'primary' : 'secondary'} disabled={request.isPending} onClick={() => request.mutate({ kind })}>
              {t('授权')}
            </Button>
            <Button disabled={open.isPending} onClick={() => open.mutate({ kind })}>
              {t('系统设置…')}
            </Button>
          </>
        )}
      </FormRow>
      {error ? (
        <FormContent>
          <InlineError error={error} />
        </FormContent>
      ) : null}
    </>
  )
}
