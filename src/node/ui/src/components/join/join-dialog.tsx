import { Dialog, DialogContent } from '@/components/ui/dialog'
import { t } from '@/lib/i18n'
import { isJoinLocked, JoinActions, JoinStepContent, useJoin } from './join-flow'

interface JoinHubDialogProps {
  open: boolean
  onOpenChange: (open: boolean) => void
}

/** 把这台设备连接到另一台设备上的 Hub，从输入地址到配对完成。设置的设备页与首次使用引导在对话框里显示它。 */
export function JoinHubDialog({ open, onOpenChange }: JoinHubDialogProps) {
  // 打开时才跟着 Node 的进度，也让每次打开都从头开始。
  return open ? <OpenDialog onClose={() => onOpenChange(false)} /> : null
}

function OpenDialog({ onClose }: { onClose: () => void }) {
  const join = useJoin()
  const cancel = () => {
    join.cancel()
    onClose()
  }
  return (
    <Dialog open onOpenChange={cancel}>
      <DialogContent
        title={t('连接到另一台 Mac 上的 Amai')}
        footer={<JoinActions join={join} onCancel={cancel} onDone={onClose} />}
        locked={isJoinLocked(join)}
        // 正在等那边的人回答时，误点一下外面不应该作废整个过程。
        onInteractOutside={(event) => event.preventDefault()}
      >
        <div className="min-h-[104px]">
          <JoinStepContent join={join} />
        </div>
      </DialogContent>
    </Dialog>
  )
}
