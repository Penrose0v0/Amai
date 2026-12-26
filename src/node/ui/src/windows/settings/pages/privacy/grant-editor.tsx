import { useMutation } from '@tanstack/react-query'
import { useId, useState } from 'react'
import { FormRow, FormSection } from '@/components/form'
import { PrivacyTopicExamples } from '@/components/privacy'
import { InlineError } from '@/components/states'
import { Button } from '@/components/ui/button'
import { Switch } from '@/components/ui/choice'
import { ConfirmDialog, Dialog, DialogContent } from '@/components/ui/dialog'
import { Spinner } from '@/components/ui/feedback'
import { Input } from '@/components/ui/input'
import { Select } from '@/components/ui/menu'
import { PrivacyService } from '@/gen/amai/v1/privacy_pb'
import { t } from '@/lib/i18n'
import { GRANTABLE_LEVELS, privacyLevelName } from '@/lib/privacy'
import { rpcMutation } from '@/lib/rpc'
import {
  draftPrincipal,
  draftProblem,
  GRANT_SCOPES,
  grantErrorText,
  grantRequest,
  needsConfirmation,
  OBSERVATION,
  scopeName,
  topicOf,
  type AgentKind,
  type Grant,
  type GrantDraft,
} from './grants'

interface GrantEditorProps {
  initial: GrantDraft
  /** 已有的授权：新增时不能与它们重复。 */
  grants: readonly Grant[]
  onClose: () => void
  onSaved: (principal: string) => void
}

/** 新增或修改一个外部 Agent 的授权。上限最高到 L2；选 L2 时保存之前再问一次。 */
export function GrantEditor({ initial, grants, onClose, onSaved }: GrantEditorProps) {
  const [draft, setDraft] = useState(initial)
  const [problem, setProblem] = useState<string>()
  const [confirming, setConfirming] = useState(false)
  const save = useMutation(rpcMutation(PrivacyService.method.setGrant))
  const form = useId()
  const isNew = !draft.editing
  const principal = draftPrincipal(draft)
  const name = scopeName(draft.scope) ?? draft.scope
  const topic = topicOf(draft.scope)
  const error = problem ?? (save.isError ? grantErrorText(save.error) : undefined)

  const change = (next: Partial<GrantDraft>) => {
    setDraft((current) => ({ ...current, ...next }))
    setProblem(undefined)
    save.reset()
  }
  const write = () => save.mutate(grantRequest(draft), { onSuccess: () => onSaved(principal ?? '') })
  const submit = () => {
    if (save.isPending) return
    const found = draftProblem(draft, grants)
    setProblem(found)
    save.reset()
    if (found !== undefined) return
    if (needsConfirmation(draft)) setConfirming(true)
    else write()
  }

  return (
    <Dialog open onOpenChange={(open) => (open || save.isPending ? undefined : onClose())}>
      <DialogContent
        title={isNew ? t('添加授权') : t('修改授权')}
        className="w-[500px]"
        locked={save.isPending}
        // 点到外面不关闭：填了一半的内容会丢。
        onInteractOutside={(event) => event.preventDefault()}
        footer={
          <>
            <Button size="medium" disabled={save.isPending} onClick={onClose}>
              {t('取消')}
            </Button>
            <Button size="medium" variant="primary" type="submit" form={form} disabled={save.isPending}>
              {save.isPending ? <Spinner className="icon-13" /> : null}
              {t('保存')}
            </Button>
          </>
        }
      >
        <form
          id={form}
          className="flex flex-col gap-5"
          onSubmit={(event) => {
            event.preventDefault()
            submit()
          }}
        >
          <FormSection footer={isNew && draft.kind === 'mcp' ? <p>{t('名称就是启动 amai-mcp 时 --client 后面的名字。名称对不上的客户端读不到任何数据。')}</p> : null}>
            {isNew ? (
              <>
                <FormRow label={t('类型')}>
                  {(control) => (
                    <Select<AgentKind>
                      {...control}
                      value={draft.kind}
                      onValueChange={(kind) => change({ kind })}
                      options={[
                        { value: 'mcp', label: t('MCP 客户端') },
                        { value: 'other', label: t('其他外部 Agent') },
                      ]}
                    />
                  )}
                </FormRow>
                <FormRow label={t('名称')}>
                  {(control) => (
                    <Input
                      {...control}
                      autoFocus={initial.name === ''}
                      className="w-64"
                      placeholder={draft.kind === 'mcp' ? 'claude-desktop' : 'agent-name'}
                      aria-invalid={problem !== undefined && principal === undefined}
                      value={draft.name}
                      onChange={(event) => change({ name: event.target.value })}
                    />
                  )}
                </FormRow>
              </>
            ) : null}
            <FormRow label={t('标识')}>
              <span className="font-mono text-callout break-all">{principal ?? '—'}</span>
            </FormRow>
            <FormRow label={t('范围')}>
              {isNew
                ? (control) => (
                    <Select
                      {...control}
                      value={draft.scope}
                      onValueChange={(scope) => change({ scope })}
                      options={GRANT_SCOPES.map((scope) => ({ value: scope, label: scopeName(scope) }))}
                    />
                  )
                : name}
            </FormRow>
          </FormSection>

          <FormSection
            footer={
              <>
                <p>
                  {needsConfirmation(draft)
                    ? t('L2 是高敏感内容，例如医疗信息、证件号、账户和薪资。保存时会再向你确认一次。')
                    : t('这个 Agent 能读到不超过上限的内容。')}
                </p>
                <p>{t('未分类、L3 和 L4 的内容不会开放给外部 Agent，所以上限最高只到 L2。')}</p>
                {draft.scope === OBSERVATION ? <p>{t('图像授权默认关闭。开启后，这个 Agent 可以读取脱敏后的屏幕画面。')}</p> : null}
              </>
            }
          >
            <FormRow label={t('等级上限')}>
              {(control) => (
                <Select
                  {...control}
                  value={String(draft.maxLevel)}
                  onValueChange={(level) => change({ maxLevel: Number(level) })}
                  options={GRANTABLE_LEVELS.map((level) => ({ value: String(level), label: privacyLevelName(level) }))}
                />
              )}
            </FormRow>
            {draft.scope === OBSERVATION ? (
              <FormRow label={t('允许读取图像')}>
                {(control) => <Switch {...control} checked={draft.allowsImages} onCheckedChange={(allowsImages) => change({ allowsImages })} />}
              </FormRow>
            ) : null}
          </FormSection>

          {error ? (
            <div key={error} ref={reveal}>
              <InlineError error={error} className="px-2.5" />
            </div>
          ) : null}

          {topic ? (
            <section className="px-2.5">
              <h3 className="mb-1.5 text-headline">{t('这个主题的等级示例')}</h3>
              <PrivacyTopicExamples topics={[topic]} />
            </section>
          ) : null}
        </form>

        <ConfirmDialog
          open={confirming}
          onOpenChange={setConfirming}
          title={t('允许这个外部 Agent 读取 L2 高敏感内容？')}
          description={t(
            '{0} 将能读取「{1}」里标为 L2 的内容，例如医疗信息、证件号、账户和薪资。它读到的内容会离开这台 Mac，发送给它背后的服务；发出去之后无法收回。',
            principal ?? '',
            name,
          )}
          confirmLabel={t('允许读取 L2')}
          destructive
          onConfirm={() => {
            setConfirming(false)
            write()
          }}
        />
      </DialogContent>
    </Dialog>
  )
}

/** 例子很长时，出错的说明可能在看不见的地方：出现时滚进来。 */
const reveal = (element: HTMLElement | null) => element?.scrollIntoView({ block: 'nearest' })
