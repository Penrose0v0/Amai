import { useMutation } from '@tanstack/react-query'
import { ConfirmDialog } from '@/components/ui/dialog'
import { DeviceService } from '@/gen/amai/node/v1/devices_pb'
import { errorText } from '@/lib/errors'
import { t } from '@/lib/i18n'
import { rpcMutation } from '@/lib/rpc'

interface SwitchHubDialogProps {
  open: boolean
  onOpenChange: (open: boolean) => void
  /** 要接回去的 Hub 的名称。没有给出时是改用这台设备自己的。 */
  toHub?: string
}

/** 换到另一边的 Hub 之前确认。两边的数据都留在原处，应用重新启动后生效。 */
export function SwitchHubDialog({ open, onOpenChange, toHub }: SwitchHubDialogProps) {
  const switchHub = useMutation({ ...rpcMutation(DeviceService.method.switchHub), onSuccess: () => onOpenChange(false) })
  const change = (next: boolean) => {
    switchHub.reset()
    onOpenChange(next)
  }
  return (
    <ConfirmDialog
      open={open}
      onOpenChange={change}
      title={toHub === undefined ? t('改用这台 Mac 上的 Amai？') : t('重新连接到「{0}」？', toHub)}
      description={
        toHub === undefined
          ? t('之后的屏幕记录保存在这台 Mac 上，看到的也是这台 Mac 自己的记忆。那台 Mac 上的内容保持不变，以后可以再连接回去。')
          : t('之后的屏幕记录会上传到那台 Mac。这台 Mac 上现有的记忆留在原处，不会合并过去。')
      }
      confirmLabel={t('重新启动 Amai')}
      pending={switchHub.isPending}
      error={switchHub.isError ? errorText(switchHub.error) : undefined}
      onConfirm={() => switchHub.mutate({ remote: toHub !== undefined })}
    />
  )
}
