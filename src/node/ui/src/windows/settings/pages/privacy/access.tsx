/** 谁能读到 Amai 里的内容：内置助手（只读）、外部 Agent（在这里授权、修改、撤销），以及授权表里的其他记录。 */
import { useMutation, useQuery } from '@tanstack/react-query'
import { useRef, useState } from 'react'
import { FormContent, FormRow, FormSection } from '@/components/form'
import { PrivacyBadge } from '@/components/privacy'
import { InlineError } from '@/components/states'
import { Button } from '@/components/ui/button'
import { Tooltip } from '@/components/ui/feedback'
import { DeviceService } from '@/gen/amai/node/v1/devices_pb'
import { PrivacyService } from '@/gen/amai/v1/privacy_pb'
import { errorText } from '@/lib/errors'
import { t } from '@/lib/i18n'
import { privacyLevelName } from '@/lib/privacy'
import { rpcMutation, rpcQuery } from '@/lib/rpc'
import { GrantEditor } from './grant-editor'
import { agentKind, agentName, editingDraft, grantSummary, groupGrants, isEditable, newDraft, scopeName, topicNote, type Grant, type GrantDraft } from './grants'

export function AccessSections() {
  const { data, error, refetch } = useQuery(rpcQuery(PrivacyService.method.listGrants, {}))
  if (data) return <Access grants={data.grants} />
  if (!error) return null
  return (
    <FormSection title={t('外部 Agent 的访问授权')}>
      <FormContent>
        <InlineError error={t('无法读取授权：{0}', errorText(error))} onRetry={() => void refetch()} />
      </FormContent>
    </FormSection>
  )
}

function Access({ grants }: { grants: readonly Grant[] }) {
  const { assistant, agents, others } = groupGrants(grants)
  const [draft, setDraft] = useState<GrantDraft>()
  const addButton = useRef<HTMLButtonElement>(null)
  const locate = useMutation(rpcMutation(DeviceService.method.locateAgent))
  const revoke = useMutation(rpcMutation(PrivacyService.method.removeGrant))

  /** `button` 是用户按下的那一个：撤销之后它就没有了，用键盘的人不能跟着丢了位置。 */
  const revokeGrant = ({ principal, scope }: Grant, button: HTMLButtonElement) => {
    const focused = document.activeElement === button
    revoke.mutate({ principal, scope }, { onSuccess: () => (focused ? addButton.current?.focus({ preventScroll: true }) : undefined) })
  }

  return (
    <>
      <AssistantSection grants={assistant} />
      <FormSection
        title={t('外部 Agent 的访问授权')}
        footer={
          <>
            <p>{t('上限最高是 L2，开放 L2 需要你单独确认。未分类、L3 和 L4 的内容不会开放给任何外部 Agent。')}</p>
            <p>
              {t(
                '活动记录和屏幕历史还受类别限制：内容涉及的每个类别都开放了，才读得到。类别由记忆模型在第一次读到之前判断；没有可用的模型时，没有判断过的内容只对开放了全部类别的 Agent 可见。',
              )}
            </p>
          </>
        }
      >
        <FormContent>
          {t('外部 Agent（MCP 客户端等）只有在这里有授权记录时才能读取数据，而且只能读到不超过上限的内容。等级不等于授权：一条数据标成 L1，只说明它最多可以开放到 L1。')}
        </FormContent>
        {agents.length === 0 ? <FormContent className="text-muted-foreground">{t('还没有任何授权：外部 Agent 现在读不到任何数据。')}</FormContent> : null}
        {locate.data?.onAnotherDevice ? (
          <FormContent role="status" className="text-callout text-muted-foreground">
            {t('授权已保存。「{0}」是另一台设备上的 Agent，这项授权对它生效；要在这台 Mac 上使用，请换一个名称另外授权。', agentName(locate.variables.principal ?? ''))}
          </FormContent>
        ) : null}
        <FormContent>
          <Button ref={addButton} onClick={() => setDraft(newDraft(grants))}>
            {t('添加授权…')}
          </Button>
        </FormContent>
      </FormSection>

      {agents.map(({ principal, grants: rows }) => (
        <FormSection
          key={principal}
          title={
            <>
              <span className="break-all">{`${agentName(principal)} · ${agentKind(principal)}`}</span>
              <span className="block font-mono text-caption font-normal break-all text-muted-foreground select-text">{principal}</span>
            </>
          }
        >
          {rows.map((grant) => (
            <GrantRow key={grant.scope} grant={grant} busy={revoke.isPending} onEdit={() => setDraft(editingDraft(grant))} onRevoke={(button) => revokeGrant(grant, button)} />
          ))}
          {revoke.isError && revoke.variables.principal === principal ? (
            <FormContent>
              <InlineError error={t('没有撤销：{0}', errorText(revoke.error))} />
            </FormContent>
          ) : null}
          <TopicNote grants={rows} />
          <FormContent>
            <Button onClick={() => setDraft(newDraft(grants, principal))}>{t('为这个 Agent 添加范围…')}</Button>
          </FormContent>
        </FormSection>
      ))}

      {others.length > 0 ? <OtherSection grants={others} /> : null}

      {draft ? (
        <GrantEditor
          initial={draft}
          grants={grants}
          onClose={() => setDraft(undefined)}
          onSaved={(principal) => {
            setDraft(undefined)
            // 同名的 Agent 可能已经在另一台设备上：那样的话授权对它生效，要告诉用户。查不出来时不提示，授权已经保存了。
            if (draft.editing) locate.reset()
            else locate.mutate({ principal })
          }}
        />
      ) : null}
    </>
  )
}

function GrantRow({ grant, busy, onEdit, onRevoke }: { grant: Grant; busy: boolean; onEdit: () => void; onRevoke: (button: HTMLButtonElement) => void }) {
  const name = scopeName(grant.scope) ?? grant.scope
  const editable = isEditable(grant)
  return (
    <FormRow label={name} description={grantSummary(grant)}>
      <Button aria-label={`${t('修改')}: ${name}`} disabled={!editable} onClick={onEdit}>
        {t('修改')}
      </Button>
      <Tooltip content={t('撤销之后，这个 Agent 在这个范围什么都读不到')}>
        <Button aria-label={`${t('撤销')}: ${name}`} disabled={!editable || busy} onClick={(event) => onRevoke(event.currentTarget)}>
          {t('撤销')}
        </Button>
      </Tooltip>
    </FormRow>
  )
}

/** 助手与外部 Agent 用同一套规则。这里只显示，在「助手」里修改。 */
function AssistantSection({ grants }: { grants: readonly Grant[] }) {
  return (
    <FormSection
      title={t('助手的访问授权')}
      footer={<p>{t('助手和外部 Agent 用同一套规则：只读得到授权范围里、不超过上限的内容，未分类、L3 和 L4 的内容读不到。在设置的「助手」里修改。')}</p>}
    >
      {grants.length === 0 ? <FormContent className="text-muted-foreground">{t('助手现在读不到任何记忆、活动或屏幕历史。')}</FormContent> : null}
      {grants.map(({ scope, maxLevel }) => (
        <FormRow key={scope} label={scopeName(scope) ?? scope}>
          <PrivacyBadge level={maxLevel} />
        </FormRow>
      ))}
      <TopicNote grants={grants} />
    </FormSection>
  )
}

function OtherSection({ grants }: { grants: readonly Grant[] }) {
  return (
    <FormSection title={t('其他记录')} footer={<p>{t('这些记录不属于外部 Agent 或助手，在这里只能查看。')}</p>}>
      {grants.map(({ principal, scope, maxLevel }) => (
        <FormRow
          key={`${principal}\n${scope}`}
          label={<span className="break-all">{`${principal} · ${scopeName(scope) ?? scope}`}</span>}
          description={t('上限 {0}', privacyLevelName(maxLevel))}
        />
      ))}
    </FormSection>
  )
}

function TopicNote({ grants }: { grants: readonly Grant[] }) {
  const note = topicNote(grants)
  if (!note) return null
  return <FormContent className={note.isWarning ? 'text-callout text-warning' : 'text-callout text-muted-foreground'}>{note.text}</FormContent>
}
