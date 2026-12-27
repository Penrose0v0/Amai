/**
 * 与另一台机器上的 Amai Agent 配对：输入地址，那台机器显示验证码，在这里输入。
 *
 * 过程由 Node 推进，`pairing` 是它给出的当前这一步；配对完成、或在别的窗口里取消之后它就没有了，对话框随之关上。
 */
import { useId, useState, type FormEvent, type ReactNode } from 'react'
import { InlineError } from '@/components/states'
import { Button } from '@/components/ui/button'
import { Dialog, DialogContent } from '@/components/ui/dialog'
import { Spinner } from '@/components/ui/feedback'
import { Input } from '@/components/ui/input'
import { AgentPairingStep, AgentProblemKind, AgentService, type AgentPairing, type AgentProblem } from '@/gen/amai/node/v1/agent_pb'
import { agentProblemText } from '@/lib/agent'
import { t } from '@/lib/i18n'
import { useAgentAction } from './agent-action'

const CODE_LENGTH = 8

export function AgentPairingDialog({ pairing: { step, address: initialAddress, problem } }: { pairing: AgentPairing }) {
  const formId = useId()
  const [address, setAddress] = useState(initialAddress)
  const [code, setCode] = useState('')
  const action = useAgentAction()
  const cancelling = useAgentAction()

  const enteringCode = step === AgentPairingStep.CODE || step === AgentPairingStep.CHECKING
  const canContinue =
    (step === AgentPairingStep.ADDRESS && address.trim() !== '') || (step === AgentPairingStep.CODE && code.replace(/[^\p{L}\p{N}]/gu, '').length === CODE_LENGTH)
  const next = (event: FormEvent) => {
    event.preventDefault()
    if (!canContinue) return
    if (step === AgentPairingStep.CODE) action.run(AgentService.method.submitAgentPairingCode, { code })
    else action.run(AgentService.method.requestAgentPairing, { address })
  }
  const cancel = () => cancelling.run(AgentService.method.cancelAgentPairing, {})

  // 输错了、或者这一次作废了，要重新输入。只是网络断了一下时验证码还有效，留着可以直接再试。
  const [lastStep, setLastStep] = useState(step)
  if (step !== lastStep) {
    setLastStep(step)
    if (step !== AgentPairingStep.CHECKING && problem?.kind !== AgentProblemKind.UNREACHABLE) setCode('')
  }

  const failure = action.error ?? cancelling.error
  return (
    <Dialog open onOpenChange={cancel}>
      <DialogContent
        title={t('连接另一台机器上的 Amai Agent')}
        // 去看那台机器上的验证码时，误点一下外面不应该作废整个过程。
        onInteractOutside={(event) => event.preventDefault()}
        footer={
          <>
            <Button size="medium" onClick={cancel}>
              {t('取消')}
            </Button>
            <Button type="submit" form={formId} variant="primary" size="medium" disabled={!canContinue}>
              {enteringCode ? t('配对') : t('下一步')}
            </Button>
          </>
        }
      >
        <form id={formId} onSubmit={next} className="flex min-h-[104px] flex-col gap-3.5">
          {enteringCode ? (
            <>
              <p className="text-muted-foreground">
                <WithCode text={t('那台机器的屏幕上显示着一个验证码，在这里输入。没有接显示器的机器，可以在它的终端里运行 `amai-agent clients pair` 查看。')} />
              </p>
              {/* 核对时只是不能改，不停用：停用会丢掉焦点，输错了还得再点一次输入框。 */}
              <Input
                key="code"
                autoFocus
                aria-label={t('验证码')}
                className="h-9 px-3 font-mono text-title2 read-only:opacity-60"
                placeholder="XXXX-XXXX"
                readOnly={step === AgentPairingStep.CHECKING}
                value={code}
                onChange={(event) => setCode(event.target.value)}
              />
              {step === AgentPairingStep.CHECKING ? <Working>{t('正在核对…')}</Working> : null}
            </>
          ) : (
            <>
              <p className="text-muted-foreground">{t('那台机器上的 Amai Agent 要正在运行，并且允许其他设备连接。输入它的地址。')}</p>
              <Input
                key="address"
                autoFocus
                aria-label={t('地址')}
                className="read-only:opacity-60"
                placeholder="192.168.1.5"
                readOnly={step === AgentPairingStep.REQUESTING}
                value={address}
                onChange={(event) => setAddress(event.target.value)}
              />
              {step === AgentPairingStep.REQUESTING ? <Working>{t('正在连接…')}</Working> : null}
            </>
          )}
          {problem ? <Problem error={pairingProblemText(problem)} /> : null}
          {failure ? <Problem error={failure} /> : null}
        </form>
      </DialogContent>
    </Dialog>
  )
}

function Working({ children }: { children: ReactNode }) {
  return (
    <p role="status" className="flex items-center gap-2 text-muted-foreground">
      <Spinner />
      {children}
    </p>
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

/** 反引号里的是要原样输入的命令。 */
function WithCode({ text }: { text: string }) {
  return text.split('`').map((part, index) =>
    index % 2 === 0 ? (
      part
    ) : (
      <code key={index} className="font-mono text-foreground select-text">
        {part}
      </code>
    ),
  )
}

/** 配对时的说法：同一种问题在这里要告诉用户检查什么。 */
function pairingProblemText(problem: AgentProblem): string {
  switch (problem.kind) {
    case AgentProblemKind.INVALID_ADDRESS:
      return t('地址的格式不对。可以输入 IP 地址或主机名，例如 192.168.1.5。')
    case AgentProblemKind.UNREACHABLE:
      return t('连不上这个地址。请确认那台机器上的 Amai Agent 正在运行，并且允许其他设备连接。如果系统问过是否允许 Amai 查找本地网络上的设备，需要选择允许。')
    case AgentProblemKind.NOT_VERIFIED:
    case AgentProblemKind.IDENTITY_MISMATCH:
      return t('无法确认对方就是你要连接的 Agent，没有完成配对。请检查地址后重新开始。')
    case AgentProblemKind.WRONG_CODE:
      return t('验证码不对，还可以再试 {0} 次。', problem.attemptsLeft)
    case AgentProblemKind.TOO_MANY_WRONG_CODES:
      return t('验证码输错的次数太多，请重新开始。')
    case AgentProblemKind.EXPIRED:
      return t('验证码已过期，请重新开始。')
    default:
      return problem.kind === AgentProblemKind.REFUSED && (problem.code === 'not_found' || problem.code === 'timeout') ? t('请求已过期，请重新开始。') : agentProblemText(problem)
  }
}
