/**
 * 把这台设备连接到另一台设备上的 Hub：输入地址，等那边允许，输入那边显示的验证码，重新启动（ADR-0027）。
 * 对话框（join-dialog.tsx）与单独的窗口（join-window.tsx）各自排版，内容与按钮都在这里。
 *
 * 过程由 Node 推进，这里只显示它给出的步骤：窗口关掉再打开，还在原来的那一步。
 */
import { useMutation } from '@tanstack/react-query'
import { CircleCheck } from 'lucide-react'
import { useId, useState, type FormEvent, type ReactNode } from 'react'
import { InlineError } from '@/components/states'
import { Button } from '@/components/ui/button'
import { Spinner } from '@/components/ui/feedback'
import { Input } from '@/components/ui/input'
import { DeviceService, JoinError, JoinStep, type JoinState } from '@/gen/amai/node/v1/devices_pb'
import { NodeService } from '@/gen/amai/node/v1/node_pb'
import { t } from '@/lib/i18n'
import { rpcMutation } from '@/lib/rpc'
import { useWatch } from '@/lib/streams'
import { joinErrorText } from './join-text'

const CODE_LENGTH = 8

export type Join = ReturnType<typeof useJoin>

export function useJoin() {
  const formId = useId()
  const [state, setState] = useState<JoinState>()
  /** 用户改过的地址；没有改过时用 Node 给出的（以前连过的 Hub）。 */
  const [typed, setTyped] = useState<string>()
  const [code, setCode] = useState('')
  useWatch(DeviceService.method.watchJoin, {}, ({ state: next }) => {
    setState(next)
    // 输错了、或者这一次作废了，要重新输入。只是网络断了一下时验证码还有效，留着可以直接再试。
    const keepsCode = next?.step === JoinStep.CHECKING || (next?.step === JoinStep.CODE && next.error !== JoinError.WRONG_CODE)
    if (!keepsCode) setCode('')
  })
  const start = useMutation(rpcMutation(DeviceService.method.startJoin))
  const submitCode = useMutation(rpcMutation(DeviceService.method.submitJoinCode))
  const cancel = useMutation(rpcMutation(DeviceService.method.cancelJoin))
  const relaunch = useMutation(rpcMutation(NodeService.method.relaunch))

  const address = typed ?? state?.address ?? ''
  const step = state?.step
  const canContinue =
    (step === JoinStep.UNSPECIFIED && address.trim() !== '') || (step === JoinStep.CODE && code.replace(/[^\p{L}\p{N}]/gu, '').length === CODE_LENGTH)

  return {
    formId,
    state,
    address,
    setAddress: setTyped,
    code,
    setCode,
    canContinue,
    next: (event: FormEvent) => {
      event.preventDefault()
      if (!canContinue) return
      if (step === JoinStep.CODE) submitCode.mutate({ code })
      else start.mutate({ address })
    },
    /** 放弃这一次。`afterwards` 在 Node 收到之后调用。 */
    cancel: (afterwards?: () => void) => cancel.mutate({}, { onSettled: afterwards }),
    relaunch,
    /** Node 自己没有接受这次操作，与配对的结果无关。 */
    failure: relaunch.error ?? submitCode.error ?? start.error,
  }
}

/** 这一步要用户看到、填写的内容。 */
export function JoinStepContent({ join }: { join: Join }) {
  const { state, failure } = join
  if (!state) return null
  const problem = joinErrorText(state.error, state.attemptsLeft)
  return (
    <form id={join.formId} onSubmit={join.next} className="flex flex-col gap-3.5">
      <StepFields join={join} state={state} />
      {problem ? <Problem error={problem} /> : null}
      {failure ? <Problem error={failure} /> : null}
    </form>
  )
}

/** 窗口不大，说明又可能很长：出现时滚动到看得见的地方。 */
function Problem({ error }: { error: unknown }) {
  return (
    <div ref={reveal}>
      <InlineError error={error} />
    </div>
  )
}

const reveal = (element: HTMLElement | null) => element?.scrollIntoView({ block: 'nearest' })

function StepFields({ join, state: { step, hubName } }: { join: Join; state: JoinState }) {
  switch (step) {
    case JoinStep.WAITING:
      return (
        <>
          <p className="text-muted-foreground">{t('请在「{0}」上允许这台 Mac 连接。允许之后，那边会显示一个验证码。', hubName)}</p>
          <Working>{t('正在等待确认…')}</Working>
        </>
      )
    case JoinStep.CODE:
    case JoinStep.CHECKING:
      return (
        <>
          <p className="text-muted-foreground">{t('输入「{0}」上显示的验证码。', hubName)}</p>
          {/* 核对时只是不能改，不停用：停用会丢掉焦点，输错了还得再点一次输入框。 */}
          <Input
            autoFocus
            aria-label={t('验证码')}
            className="h-9 px-3 font-mono text-title2 read-only:opacity-60"
            placeholder="XXXX-XXXX"
            readOnly={step === JoinStep.CHECKING}
            value={join.code}
            onChange={(event) => join.setCode(event.target.value)}
          />
          {step === JoinStep.CHECKING ? <Working>{t('正在核对…')}</Working> : null}
        </>
      )
    case JoinStep.DONE:
      return (
        <>
          <p role="status" className="flex items-start gap-1.5 text-success">
            <CircleCheck className="relative top-[2px] icon-14" aria-hidden />
            <span className="min-w-0 break-words">{t('已与「{0}」配对', hubName)}</span>
          </p>
          <p className="text-muted-foreground">{t('Amai 要重新启动一次。之后这台 Mac 的屏幕记录会存到那台 Mac，这台 Mac 上现有的记忆留在原处。')}</p>
        </>
      )
    default:
      return (
        <>
          <p className="text-muted-foreground">{t('在那台 Mac 上打开 Amai 的设置，在「设备」里打开「允许其他设备连接」，然后在这里输入它显示的地址。')}</p>
          <Input
            autoFocus
            aria-label={t('地址')}
            className="read-only:opacity-60"
            placeholder="192.168.1.5"
            readOnly={step === JoinStep.REQUESTING}
            value={join.address}
            onChange={(event) => join.setAddress(event.target.value)}
          />
          {step === JoinStep.REQUESTING ? <Working>{t('正在连接…')}</Working> : null}
        </>
      )
  }
}

function Working({ children }: { children: ReactNode }) {
  return (
    <p role="status" className="flex items-center gap-2 text-muted-foreground">
      <Spinner />
      {children}
    </p>
  )
}

/** 正在核对时不能离开：那边可能已经登记了这台设备，半途停下会留下一台没有人用的。配对完成之后只剩重新启动。 */
export function isJoinLocked({ state }: Join): boolean {
  return state?.step === JoinStep.CHECKING || state?.step === JoinStep.DONE
}

interface JoinActionsProps {
  join: Join
  onCancel: () => void
  /** Amai 开始重新启动了。 */
  onDone: () => void
}

/** 先取消、后主要操作。 */
export function JoinActions({ join, onCancel, onDone }: JoinActionsProps) {
  const step = join.state?.step ?? JoinStep.UNSPECIFIED
  if (step === JoinStep.DONE) {
    const { isPending, mutate } = join.relaunch
    // 有 key 才会是一个新的按钮，焦点才会放上去；没有时 React 沿用"取消"的那一个。
    return (
      <Button key="relaunch" autoFocus variant="primary" size="medium" disabled={isPending} onClick={() => mutate({}, { onSuccess: onDone })}>
        {t('重新启动 Amai')}
      </Button>
    )
  }
  return (
    <>
      <Button size="medium" disabled={isJoinLocked(join)} onClick={onCancel}>
        {t('取消')}
      </Button>
      <Button type="submit" form={join.formId} variant="primary" size="medium" disabled={!join.canContinue}>
        {step === JoinStep.CODE || step === JoinStep.CHECKING ? t('配对') : t('下一步')}
      </Button>
    </>
  )
}
