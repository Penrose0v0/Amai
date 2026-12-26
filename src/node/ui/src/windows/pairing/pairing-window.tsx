/**
 * 有新设备请求连接时弹出的确认窗口：问用户是否允许，显示验证码，再说明结果。窗口由外壳打开，浮在其他窗口上面、不抢键盘；
 * 页面说一声"不用再问了"（DismissPairingRequest），外壳就把它关掉。用户自己关掉窗口不算拒绝，请求会自己过期。
 *
 * 每个请求一个窗口，问的是哪一个写在地址里（`?request=…`）。地址里没有时（在浏览器里单独打开）问最新的。
 */
import { MonitorDown } from 'lucide-react'
import { useEffect, useEffectEvent, useRef, useState, type ReactNode } from 'react'
import { InlineError, LoadingState } from '@/components/states'
import { Button } from '@/components/ui/button'
import { Spinner } from '@/components/ui/feedback'
import { DeviceService } from '@/gen/amai/node/v1/devices_pb'
import { PairingService, PairingState, type PairingRequest } from '@/gen/amai/v1/pairing_pb'
import { formatTime } from '@/lib/format'
import { t } from '@/lib/i18n'
import { call } from '@/lib/rpc'
import { follow, type Approval, type Failure } from './approval'

const POLL_INTERVAL = 1500

export function PairingWindow() {
  const { approval, isLoading, isAnswering, error, approve, deny, close } = useApproval()
  if (isLoading) return error ? <InlineError error={error} className="p-6" /> : <LoadingState />
  // 已经没有要问的：窗口马上就会关掉。
  if (!approval) return null
  const name = clip(approval.request.deviceName)
  return (
    <main className="flex h-full flex-col items-center gap-3 p-[22px] text-center text-callout text-muted-foreground">
      <MonitorDown className="icon-36 shrink-0 text-link" strokeWidth={1.4} aria-hidden />
      <div role="status" className="flex min-h-0 flex-1 flex-col items-center gap-2.5 overflow-y-auto">
        {approval.step === 'asking' ? (
          <>
            <Heading>{t('「{0}」想要连接到 Amai', name)}</Heading>
            <p className="text-left">
              {t('允许之后，它可以查看、修改和删除你的全部记忆与屏幕记录，也可以修改设置、移除其他设备。名称是对方自己填的：只有你正在另一台 Mac 上操作时才允许。')}
            </p>
          </>
        ) : null}
        {approval.step === 'code' ? (
          <>
            <Heading>{t('在「{0}」上输入验证码', name)}</Heading>
            <p className="font-mono text-[34px] leading-[44px] font-semibold text-foreground select-text">{approval.code}</p>
            <p>{t('不要把验证码告诉别人。{0} 之前有效。', formatTime(approval.validUntil))}</p>
          </>
        ) : null}
        {approval.step === 'finished' ? (
          <>
            <Heading>{t('「{0}」已连接', name)}</Heading>
            <p>{t('可以在设置的「设备」里查看或移除它。')}</p>
          </>
        ) : null}
        {approval.step === 'failed' ? (
          <>
            <Heading>{t('「{0}」没有连接', name)}</Heading>
            <p>{failureText(approval.failure)}</p>
          </>
        ) : null}
      </div>
      {/* 没有回车就触发的默认按钮：窗口可能在用户打字时弹出来。左右的顺序与各系统的对话框相同，按习惯点不会点错。 */}
      {approval.step === 'asking' ? (
        <footer className="flex w-full shrink-0 justify-between windows:flex-row-reverse">
          <Button size="medium" disabled={isAnswering} onClick={deny}>
            {t('不允许')}
          </Button>
          <Button size="medium" disabled={isAnswering} onClick={approve}>
            {isAnswering ? <Spinner className="icon-13" /> : null}
            {t('允许')}
          </Button>
        </footer>
      ) : null}
      {approval.step === 'finished' || approval.step === 'failed' ? (
        <Button size="medium" onClick={close}>
          {t('好')}
        </Button>
      ) : null}
    </main>
  )
}

const LONGEST_NAME = 40

/** 名称是对方自己填的，可以很长：截短，不让它把下面的提醒挤到看不见的地方。 */
function clip(name: string): string {
  const characters = [...name]
  return characters.length > LONGEST_NAME ? `${characters.slice(0, LONGEST_NAME).join('')}…` : name
}

function Heading({ children }: { children: ReactNode }) {
  return <h1 className="max-w-full text-headline text-balance break-words text-foreground">{children}</h1>
}

function failureText(failure: Failure): string {
  switch (failure) {
    case 'code-expired':
      return t('验证码已过期，请在新设备上重新开始。')
    case 'too-many-wrong-codes':
      return t('验证码输错的次数太多，请在新设备上重新开始。')
    case 'request-closed':
      return t('请求已经失效，请在新设备上重新开始。')
  }
}

function useApproval() {
  const [approval, setApproval] = useState<Approval>()
  const [isLoading, setLoading] = useState(true)
  const [isAnswering, setAnswering] = useState(false)
  const [error, setError] = useState<unknown>()
  const answered = useRef(new Set<string>())

  /** 这个请求不用再问：外壳可以关掉窗口了。 */
  const settle = ({ requestId }: PairingRequest) => {
    if (answered.current.has(requestId)) return
    answered.current.add(requestId)
    // 没有送到时外壳会在请求过期之后自己关掉窗口。
    call(DeviceService.method.dismissPairingRequest, { requestId }).catch(() => undefined)
  }

  const receive = useEffectEvent((all: readonly PairingRequest[]) => {
    // 自己的回答还没有结果：列表里的新状态可能正是它造成的。
    if (isAnswering) return
    const asked = new URLSearchParams(location.search).get('request')
    const requests = asked ? all.filter(({ requestId }) => requestId === asked) : all
    const next = follow(approval, requests, answered.current)
    // 在别处回答过的：不为它留着一个空的窗口。
    for (const request of requests) {
      if (request.state !== PairingState.PENDING && request.requestId !== next?.request.requestId) settle(request)
    }
    setApproval(next)
    setLoading(false)
  })

  useEffect(() => {
    const controller = new AbortController()
    void poll(controller.signal, (requests) => receive(requests), setError)
    return () => controller.abort()
  }, [])

  const close = () => {
    if (approval) settle(approval.request)
    setApproval(undefined)
  }
  const approve = async () => {
    if (!approval) return
    const { request } = approval
    setAnswering(true)
    try {
      const { code, expiresInSeconds } = await call(PairingService.method.approvePairingRequest, { requestId: request.requestId })
      setApproval({ step: 'code', request, code, validUntil: new Date(Date.now() + expiresInSeconds * 1000) })
    } catch {
      setApproval({ step: 'failed', request, failure: 'request-closed' })
    }
    setAnswering(false)
  }
  const deny = async () => {
    if (!approval) return
    setAnswering(true)
    // 没有送到也不要紧：没有人允许，请求会自己过期。
    await call(PairingService.method.denyPairingRequest, { requestId: approval.request.requestId }).catch(() => undefined)
    setAnswering(false)
    close()
  }
  return { approval, isLoading, isAnswering, error, approve, deny, close }
}

/** 一直读下去，直到取消。暂时读不到时保持原样，下一次再读。 */
async function poll(signal: AbortSignal, receive: (requests: readonly PairingRequest[]) => void, fail: (error: unknown) => void): Promise<void> {
  while (!signal.aborted) {
    try {
      receive((await call(PairingService.method.listPairingRequests, {}, { signal })).requests)
    } catch (error) {
      if (!signal.aborted) fail(error)
    }
    await new Promise((resolve) => setTimeout(resolve, POLL_INTERVAL))
  }
}
