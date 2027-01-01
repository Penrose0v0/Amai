/** 输入框下面的一行：做事之前问到什么程度，由哪个模型回答。从下一个问题起生效，以后新的对话也沿用。 */
import type { MessageInitShape } from '@bufbuild/protobuf'
import { useQuery } from '@tanstack/react-query'
import { ChevronDown } from 'lucide-react'
import { type ReactNode, useState } from 'react'
import { Button } from '@/components/ui/button'
import { ConfirmDialog } from '@/components/ui/dialog'
import { Spinner } from '@/components/ui/feedback'
import { Menu, MenuContent, MenuLabel, MenuRadioGroup, MenuRadioItem, MenuTrigger } from '@/components/ui/menu'
import type { AgentSettings } from '@/gen/amai/node/v1/agent_pb'
import { AssistantService, type ChooseAnsweringRequestSchema, type Conversation, type ListModelsResponse } from '@/gen/amai/node/v1/assistant_pb'
import { agentProblemText, ALLOW_ALL, AUTO, backendName, isUsable, permissionsFor } from '@/lib/agent'
import { t } from '@/lib/i18n'
import { rpcQuery } from '@/lib/rpc'
import { dragsPanel } from './panel'

interface AnsweringProps {
  settings: AgentSettings
  conversation: Conversation
  onChoose: (choice: MessageInitShape<typeof ChooseAnsweringRequestSchema>) => void
  /** 菜单关上之后键盘回到输入框。 */
  onClosed: () => void
}

export function Answering({ settings, conversation, onChoose, onClosed }: AnsweringProps) {
  const backend = conversation.backend || settings.defaultBackend
  return (
    <div {...dragsPanel()} className="-mt-2 flex shrink-0 items-center justify-between gap-2 px-3 pb-2">
      <PermissionsMenu
        settings={settings}
        backend={backend}
        permissions={conversation.permissions || settings.permissions}
        onChoose={(permissions) => onChoose({ permissions })}
        onClosed={onClosed}
      />
      <ModelMenu settings={settings} backend={backend} model={conversation.model} onChoose={(model) => onChoose({ model })} onClosed={onClosed} />
    </div>
  )
}

function Trigger({ label, children }: { label: string; children: string }) {
  return (
    <MenuTrigger asChild>
      <Button variant="ghost" className="min-w-0 shrink gap-1 px-2 text-sub text-muted-foreground" aria-label={t('{0}：{1}', label, children)} title={label}>
        <span className="truncate">{children}</span>
        <ChevronDown className="icon-12" aria-hidden />
      </Button>
    </MenuTrigger>
  )
}

interface PermissionsMenuProps {
  settings: AgentSettings
  backend: string
  permissions: string
  onChoose: (permissions: string) => void
  onClosed: () => void
}

function PermissionsMenu({ settings, backend, permissions, onChoose, onClosed }: PermissionsMenuProps) {
  const [allowingAll, setAllowingAll] = useState(false)
  const offered = permissionsFor(settings, backend)
  // 不能自己判断的执行层照样逐次询问：按实际的样子显示。
  const current = permissions === AUTO && !offered.some(({ value }) => value === AUTO) ? 'approve-reads' : permissions
  const choose = (next: string) => {
    if (next === current) return
    if (next === ALLOW_ALL) setAllowingAll(true)
    else onChoose(next)
  }
  return (
    <>
      <Menu>
        <Trigger label={t('做事之前')}>{offered.find(({ value }) => value === current)?.name() ?? current}</Trigger>
        <MenuContent side="top" className="max-w-[min(320px,calc(100vw-24px))]" onCloseAutoFocus={returnTo(onClosed)}>
          <MenuRadioGroup value={current} onValueChange={choose}>
            {offered.map(({ value, name, detail }) => (
              <MenuRadioItem key={value} value={value}>
                <span className="py-0.5">
                  {name()}
                  <span className="block text-sub opacity-70">{detail()}</span>
                </span>
              </MenuRadioItem>
            ))}
          </MenuRadioGroup>
        </MenuContent>
      </Menu>
      <ConfirmDialog
        open={allowingAll}
        onOpenChange={setAllowingAll}
        title={t('这段对话里全部直接允许？')}
        description={t('Agent 在「{0}」上运行任何命令、修改或删除任何文件之前都不再问你。权限等级是「与 Agent 所在电脑相同」的设备也一样；其他设备仍然按「设备操控」里的授权。', settings.machine)}
        confirmLabel={t('全部直接允许')}
        destructive
        onConfirm={() => {
          setAllowingAll(false)
          onChoose(ALLOW_ALL)
        }}
      />
    </>
  )
}

interface ModelMenuProps {
  settings: AgentSettings
  backend: string
  /** 空：执行层自己的默认模型。 */
  model: string
  onChoose: (model: { backend: string; model: string }) => void
  onClosed: () => void
}

function ModelMenu({ settings, backend, model, onChoose, onClosed }: ModelMenuProps) {
  const [open, setOpen] = useState(false)
  // 打开时才问：Agent 得启动执行层才知道。问过之后，按钮上也能写出名称。
  const { data } = useQuery({ ...rpcQuery(AssistantService.method.listModels, { backend }), enabled: open })
  const name = model === '' ? t('默认模型') : (data?.models.find(({ id }) => id === model)?.name ?? model)
  const usable = settings.backends.filter((one) => isUsable(settings, one.name))
  if (usable.length === 0) return null
  return (
    <Menu open={open} onOpenChange={setOpen}>
      <Trigger label={t('模型')}>{name}</Trigger>
      <MenuContent side="top" align="end" className="max-w-[min(340px,calc(100vw-24px))]" onCloseAutoFocus={returnTo(onClosed)}>
        {usable.map((one) => (
          <BackendModels
            key={one.name}
            backend={one.name}
            // 只有一个模型在用：别的执行层里没有选中的。
            current={one.name === backend ? model : undefined}
            onChoose={(chosen) => onChoose({ backend: one.name, model: chosen })}
          />
        ))}
      </MenuContent>
    </Menu>
  )
}

function BackendModels({ backend, current, onChoose }: { backend: string; current: string | undefined; onChoose: (model: string) => void }) {
  const { data, isError } = useQuery(rpcQuery(AssistantService.method.listModels, { backend }))
  const selected = current === '' ? data?.defaultModel : current
  return (
    <MenuRadioGroup value={selected ?? ''} onValueChange={(next) => (next === selected ? undefined : onChoose(next))}>
      <MenuLabel>{backendName(backend)}</MenuLabel>
      {data?.models.map(({ id, name, description }) => (
        <MenuRadioItem key={id} value={id} title={description || undefined}>
          <span className="shrink-0">{name}</span>
          <span className="truncate text-sub opacity-70">{description}</span>
        </MenuRadioItem>
      ))}
      <ModelsState data={data} isError={isError} />
    </MenuRadioGroup>
  )
}

function ModelsState({ data, isError }: { data: ListModelsResponse | undefined; isError: boolean }): ReactNode {
  if (data && !data.problem) return null
  if (data?.problem || isError) {
    return <p className="px-6 py-1 text-sub text-warning">{data?.problem ? agentProblemText(data.problem) : t('操作没有完成，请重试。')}</p>
  }
  return (
    <p role="status" className="flex items-center gap-1.5 px-6 py-1 text-sub text-muted-foreground">
      <Spinner className="icon-12" />
      {t('正在读取…')}
    </p>
  )
}

/** 接着打开了对话框时不抢它的焦点。 */
function returnTo(onClosed: () => void) {
  return (event: Event) => {
    event.preventDefault()
    if (document.activeElement === document.body) onClosed()
  }
}
