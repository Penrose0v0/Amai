/** 设置的「高级」：文件放在哪里、升级时留下的旧数据，以及重新启动与重看引导。 */
import { useMutation, useQuery } from '@tanstack/react-query'
import { useState } from 'react'
import { FormContent, FormPage, FormRow, FormSection } from '@/components/form'
import { InlineError } from '@/components/states'
import { Button } from '@/components/ui/button'
import { ConfirmDialog } from '@/components/ui/dialog'
import { Folder, NodeService, type Leftover } from '@/gen/amai/node/v1/node_pb'
import { errorText } from '@/lib/errors'
import { formatBytes } from '@/lib/format'
import { t } from '@/lib/i18n'
import { useNodeStatus } from '@/lib/node-status'
import { rpcMutation, rpcQuery } from '@/lib/rpc'
import { forgetProgress } from '@/windows/onboarding/progress'
import { FolderRow } from '../shared/folder-row'

export default function AdvancedPage() {
  return (
    <FormPage>
      <FilesSection />
      <LeftoversSection />
      <DiagnosticsSection />
    </FormPage>
  )
}

function FilesSection() {
  const remote = useNodeStatus()?.hub?.remote ?? false
  return (
    <FormSection title={t('文件')}>
      {/* 连着别的设备上的 Hub 时，记忆不在这里，也就没有导出。 */}
      {remote ? null : <FolderRow label={t('Markdown 导出')} folder={Folder.MEMORY} />}
      <FolderRow
        label={t('数据文件夹')}
        description={
          remote
            ? t('原始缓冲、还没上传的记录，以及这台 Mac 以前自己的数据都在这里。')
            : t('主数据库、屏幕记录的图像、原始缓冲与升级前的备份都在这里。')
        }
        folder={Folder.DATA}
      />
      <FolderRow label={t('配置文件')} folder={Folder.CONFIG} />
    </FormSection>
  )
}

/** 只在确实留有旧数据时出现；刚删完时还要留着，说明结果。 */
function LeftoversSection() {
  const { data, refetch } = useQuery({ ...rpcQuery(NodeService.method.listLeftovers, {}), staleTime: 0 })
  const items = data?.items ?? []
  const [confirming, setConfirming] = useState(false)
  const remove = useMutation({
    ...rpcMutation(NodeService.method.removeLeftovers),
    onSuccess: async () => {
      await refetch()
      setConfirming(false)
    },
  })
  const reveal = useMutation(rpcMutation(NodeService.method.revealLeftovers))
  if (items.length === 0 && !remove.isSuccess) return null
  return (
    <FormSection
      title={t('升级前的数据')}
      footer={
        <p>
          {t(
            '从旧版本升级时保留下来的记忆、活动记录与备份的副本。在主窗口里删除记录不会改动这些副本。确认新版本使用正常之后可以在这里删除；删除后无法再用它们回到旧版本的数据。',
          )}
        </p>
      }
    >
      <FormRow label={t('旧版数据与备份')}>
        {items.length > 0 ? (
          <>
            <span>{formatBytes(items.reduce((sum, { bytes }) => sum + bytes, 0n))}</span>
            <Button aria-label={`${t('在访达中显示')}: ${t('旧版数据与备份')}`} disabled={reveal.isPending} onClick={() => reveal.mutate({})}>
              {t('在访达中显示')}
            </Button>
            <Button
              variant="destructive"
              disabled={remove.isPending}
              onClick={() => {
                remove.reset()
                setConfirming(true)
              }}
            >
              {t('删除…')}
            </Button>
          </>
        ) : (
          t('没有')
        )}
      </FormRow>
      {reveal.isError ? (
        <FormContent>
          <InlineError error={reveal.error} />
        </FormContent>
      ) : null}
      {remove.isSuccess && !confirming ? <FormContent role="status">{removalResult(remove.data.failed)}</FormContent> : null}
      <ConfirmDialog
        open={confirming}
        onOpenChange={setConfirming}
        title={t('删除升级前的旧版数据与备份？')}
        description={t('现在的记忆、活动记录与屏幕记录不受影响。这一步无法撤销。')}
        confirmLabel={t('删除')}
        destructive
        pending={remove.isPending}
        error={remove.isError ? errorText(remove.error) : undefined}
        onConfirm={() => remove.mutate({ ids: items.map(({ id }) => id) })}
      />
    </FormSection>
  )
}

function removalResult(failed: readonly Leftover[]): string {
  if (failed.length === 0) return t('已删除。')
  return failed.length === 1 ? t('有一项没能删除，可以在访达中手动处理。') : t('有 {0} 项没能删除，可以在访达中手动处理。', failed.length)
}

function DiagnosticsSection() {
  const relaunch = useMutation(rpcMutation(NodeService.method.relaunch))
  const reopen = useMutation({ ...rpcMutation(NodeService.method.reopenOnboarding), onMutate: forgetProgress })
  const error = relaunch.error ?? reopen.error
  return (
    <FormSection title={t('诊断')}>
      <FormRow label={t('重新启动 Amai')} description={t('修改配置文件后使用。')}>
        <Button disabled={relaunch.isPending} onClick={() => relaunch.mutate({})}>
          {t('重新启动')}
        </Button>
      </FormRow>
      <FormRow label={t('首次使用引导')}>
        <Button disabled={reopen.isPending} onClick={() => reopen.mutate({})}>
          {t('重新显示')}
        </Button>
      </FormRow>
      {error ? (
        <FormContent>
          <InlineError error={error} />
        </FormContent>
      ) : null}
    </FormSection>
  )
}
