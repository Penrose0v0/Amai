import type { DescMessage, DescMethodUnary, MessageInitShape } from '@bufbuild/protobuf'
import { useMutation } from '@tanstack/react-query'
import type { ComponentProps } from 'react'
import { ConfirmDialog } from '@/components/ui/dialog'
import { rpcMutation } from '@/lib/rpc'
import { personErrorText } from './person-errors'

type Texts = Pick<ComponentProps<typeof ConfirmDialog>, 'title' | 'description' | 'confirmLabel' | 'destructive'>

interface ConfirmWriteProps<I extends DescMessage, O extends DescMessage> extends Texts {
  method: DescMethodUnary<I, O>
  input: MessageInitShape<I>
  onClose: () => void
  /** 写入成功、对话框关闭之后。 */
  onDone?: () => void
  /** 确认之前还要决定的事；写入期间不能再改。 */
  children?: (pending: boolean) => ComponentProps<typeof ConfirmDialog>['children']
}

/** 说明会发生什么，确认之后才写入。挂载时就是打开的；失败时留着并说明原因，可以再试。 */
export function ConfirmWrite<I extends DescMessage, O extends DescMessage>({ method, input, onClose, onDone, children, ...texts }: ConfirmWriteProps<I, O>) {
  const write = useMutation({
    ...rpcMutation(method),
    onSuccess: () => {
      onClose()
      onDone?.()
    },
  })
  return (
    <ConfirmDialog
      open
      onOpenChange={onClose}
      pending={write.isPending}
      error={write.error ? personErrorText(write.error) : undefined}
      onConfirm={() => write.mutate(input)}
      {...texts}
    >
      {children?.(write.isPending)}
    </ConfirmDialog>
  )
}
