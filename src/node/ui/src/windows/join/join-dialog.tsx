import { Unfinished } from '@/components/unfinished'

interface JoinHubDialogProps {
  open: boolean
  onOpenChange: (open: boolean) => void
}

/** 把这台设备连接到另一台设备上的 Hub，从输入地址到配对完成。设置的设备页与首次使用引导在对话框里显示它。 */
export function JoinHubDialog({ open }: JoinHubDialogProps) {
  return open ? <Unfinished file="join/join-dialog.tsx" /> : null
}
