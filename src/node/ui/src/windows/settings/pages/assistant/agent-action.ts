import type { DescMessage, DescMethodUnary, MessageInitShape, MessageShape } from '@bufbuild/protobuf'
import { useMutation } from '@tanstack/react-query'
import { call } from '@/lib/rpc'

/**
 * 一节里的几个操作：同时只进行一个，只留最近一次的错误。
 *
 * 这里的错误是 Node 没有接到这次操作；Agent 那边没有做成的原因在 `AgentState` 里，由各节显示。
 */
export function useAgentAction(onAct?: () => void) {
  const { mutate, isPending, error } = useMutation({ mutationFn: (action: () => Promise<unknown>) => action() })
  return {
    pending: isPending,
    error,
    run: <I extends DescMessage, O extends DescMessage>(method: DescMethodUnary<I, O>, input: MessageInitShape<I>, onDone?: (reply: MessageShape<O>) => void) => {
      onAct?.()
      mutate(async () => {
        const reply = await call(method, input)
        onDone?.(reply)
      })
    },
  }
}

export type AgentAction = ReturnType<typeof useAgentAction>
