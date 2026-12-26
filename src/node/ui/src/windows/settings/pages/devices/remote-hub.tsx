import { useMutation } from '@tanstack/react-query'
import { useState } from 'react'
import { FormContent, FormRow, FormSection } from '@/components/form'
import { InlineError } from '@/components/states'
import { Button } from '@/components/ui/button'
import { Spinner } from '@/components/ui/feedback'
import { Input } from '@/components/ui/input'
import { ChangeHubAddressError, DeviceService, JoinError } from '@/gen/amai/node/v1/devices_pb'
import { HubPhase, NodeService, type HubConnection } from '@/gen/amai/node/v1/node_pb'
import { t } from '@/lib/i18n'
import { isComposing } from '@/lib/platform'
import { rpcMutation } from '@/lib/rpc'
import { JoinHubDialog } from '@/components/join/join-dialog'
import { joinErrorText } from '@/components/join/join-text'
import { hubPhaseName } from '../../shared/hub-connection'
import { remoteHubText } from '../../shared/issue-text'
import { SwitchHubDialog } from './switch-hub-dialog'

interface RemoteHubSectionProps {
  hub: HubConnection
  /** 版本不兼容时，该更新的是哪一边。 */
  outdated: string | undefined
}

/** 用着另一台设备上的 Hub 时：连接怎么样、换地址、重新配对、改回自己的。 */
export function RemoteHubSection({ hub, outdated }: RemoteHubSectionProps) {
  const retry = useMutation(rpcMutation(NodeService.method.retryHubConnection))
  const [dialog, setDialog] = useState<'pair' | 'disconnect'>()
  const close = () => setDialog(undefined)
  const isFine = hub.phase === HubPhase.CONNECTING || (hub.phase === HubPhase.CONNECTED && !hub.needsUpdate)
  return (
    <>
      <FormSection title={t('「{0}」上的 Amai', hub.name)} footer={t('这台 Mac 的屏幕记录存到那台 Mac，记忆也在那里。连不上的时候照常记录，之后自动补传。')}>
        <FormRow label={t('状态')}>
          <span role="status" className={isFine ? undefined : 'text-warning'}>
            {hubPhaseName(hub)}
          </span>
          {hub.phase === HubPhase.UNREACHABLE ? (
            <Button disabled={retry.isPending} onClick={() => retry.mutate({})}>
              {t('重试')}
            </Button>
          ) : null}
        </FormRow>
        {isFine ? null : (
          <FormContent className="flex flex-col gap-1 text-callout text-muted-foreground select-text">
            <p>{remoteHubText(hub)}</p>
            {outdated ? <p>{outdated}</p> : null}
          </FormContent>
        )}
        {retry.isError ? (
          <FormContent>
            <InlineError error={retry.error} />
          </FormContent>
        ) : null}
        {hub.phase === HubPhase.NEEDS_PAIRING || hub.phase === HubPhase.IDENTITY_CHANGED ? (
          <FormRow label={t('重新配对')}>
            <Button onClick={() => setDialog('pair')}>{t('开始…')}</Button>
          </FormRow>
        ) : null}
        <AddressRows address={hub.address} />
        <FormRow label={t('使用这台 Mac 自己的记忆')}>
          <Button onClick={() => setDialog('disconnect')}>{t('断开…')}</Button>
        </FormRow>
      </FormSection>
      <JoinHubDialog open={dialog === 'pair'} onOpenChange={close} />
      <SwitchHubDialog open={dialog === 'disconnect'} onOpenChange={close} />
    </>
  )
}

/** 那台设备换了地址（路由器重新分配了 IP）：证书相同就是同一个 Hub，改掉就行，不用重新配对。成功后应用重新启动。 */
function AddressRows({ address }: { address: string }) {
  const [typed, setTyped] = useState<string>()
  const [hasEdited, setHasEdited] = useState(false)
  const change = useMutation({
    ...rpcMutation(DeviceService.method.changeHubAddress),
    onSuccess: ({ error }) => (error === ChangeHubAddressError.UNSPECIFIED ? setTyped(undefined) : undefined),
  })
  if (typed === undefined) {
    return (
      <FormRow label={t('地址')}>
        {address}
        {/* 改完或取消之后焦点回到这里：输入框没有了，不处理的话用键盘的人得从头找起 */}
        <Button
          autoFocus={hasEdited}
          onClick={() => {
            setTyped(address)
            setHasEdited(true)
          }}
        >
          {t('更改…')}
        </Button>
      </FormRow>
    )
  }
  const cancel = () => {
    change.reset()
    setTyped(undefined)
  }
  const problem = change.isError ? change.error : change.isSuccess ? addressErrorText(change.data.error) : undefined
  return (
    <>
      <form
        onSubmit={(event) => {
          event.preventDefault()
          change.mutate({ address: typed })
        }}
      >
        <FormRow label={t('地址')}>
          {(control) => (
            <>
              <Input
                {...control}
                autoFocus
                className="w-[200px] read-only:opacity-60"
                readOnly={change.isPending}
                value={typed}
                onChange={(event) => setTyped(event.target.value)}
                onKeyDown={(event) => (event.key === 'Escape' && !isComposing(event.nativeEvent) && !change.isPending ? cancel() : undefined)}
              />
              <Button type="submit" disabled={change.isPending || typed.trim() === '' || typed.trim() === address}>
                {change.isPending ? <Spinner className="icon-12" /> : null}
                {t('保存')}
              </Button>
              <Button disabled={change.isPending} onClick={cancel}>
                {t('取消')}
              </Button>
            </>
          )}
        </FormRow>
      </form>
      {problem ? (
        <FormContent>
          <InlineError error={problem} />
        </FormContent>
      ) : null}
    </>
  )
}

function addressErrorText(error: ChangeHubAddressError): string | undefined {
  switch (error) {
    case ChangeHubAddressError.INVALID_ADDRESS:
      return joinErrorText(JoinError.INVALID_ADDRESS)
    case ChangeHubAddressError.UNREACHABLE:
      return joinErrorText(JoinError.UNREACHABLE)
    case ChangeHubAddressError.DIFFERENT_HUB:
      return t('这个地址上的不是现在连接的 Hub。要换成它，请重新配对。')
    default:
      return undefined
  }
}
