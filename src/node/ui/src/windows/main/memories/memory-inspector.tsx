/**
 * 一条记忆的详情。从上到下分三层，越往下越次要：
 *
 * 1. 这条记忆本身：在哪个分类与小节、正文、常用的操作，以及它受不受你的保护；
 * 2. 它和什么有关：相关人物、证据；
 * 3. 关于这条记录：隐私等级、来源日期、结构化字段、由来、更新时间，最后是历史版本（点开才读）。
 *
 * 较长的解释放在悬停提示里，不占版面。
 */
import { create } from '@bufbuild/protobuf'
import { useMutation, useQuery, useQueryClient, type InfiniteData, type QueryClient } from '@tanstack/react-query'
import { ChevronDown, Info, Lock, Sparkles, Trash2, TriangleAlert, type LucideIcon } from 'lucide-react'
import { useState, type ReactNode } from 'react'
import { Inspector, InspectorSection } from '@/components/inspector'
import { FactList, FactRow, TagChip } from '@/components/list'
import { PrivacyBasis, PrivacyLevelMenu } from '@/components/privacy'
import { InlineError, LoadingState, QuietNotice } from '@/components/states'
import { Button } from '@/components/ui/button'
import { ConfirmDialog } from '@/components/ui/dialog'
import { Spinner, Tooltip } from '@/components/ui/feedback'
import { Menu, MenuContent, MenuItem, MenuSeparator, MenuTrigger } from '@/components/ui/menu'
import { EvidenceService } from '@/gen/amai/v1/evidence_pb'
import { GetMemoryResponseSchema, MemoryService, type GetMemoryResponse, type MemoryRevision } from '@/gen/amai/v1/memory_pb'
import { PeopleService } from '@/gen/amai/v1/people_pb'
import { MemoryStatus, type MemoryRecord } from '@/gen/amai/v1/records_pb'
import { isNotFound } from '@/lib/errors'
import { formatDateTime, toDate } from '@/lib/format'
import { t } from '@/lib/i18n'
import { privacyLevelAudience } from '@/lib/privacy'
import { call, invalidate, rpcQuery, scopeKey } from '@/lib/rpc'
import { EvidenceList } from './evidence-list'
import { memoryErrorText, memoryLocation, memoryStatusName, originName, protectionReasons } from './labels'
import { RelatedPeople } from './people'

interface MemoryInspectorProps {
  memoryId: string
  /** 打开它的那次操作要交代的一句话，做了别的操作之后就不再显示。 */
  notice?: string
  onEdit: (memory: MemoryRecord) => void
  onClose: () => void
}

/** 换一条时要重新挂载（给它不同的 `key`）：滚动的位置、展开的历史版本与失败的说明都只属于这一条。 */
export function MemoryInspector({ memoryId, onClose, ...props }: MemoryInspectorProps) {
  const client = useQueryClient()
  const detail = useQuery({ ...rpcQuery(MemoryService.method.getMemory, { id: memoryId }), placeholderData: () => listed(client, memoryId) })
  const content = () => {
    if (isNotFound(detail.error)) return <Message icon={Trash2} title={t('这条记忆已不存在')} detail={t('它可能刚被删除。')} />
    if (detail.data?.memory) return <MemoryDetail memory={detail.data.memory} onClose={onClose} {...props} />
    if (!detail.error) return <LoadingState className="py-10" />
    return (
      <Message icon={TriangleAlert} title={t('无法读取这条记忆')} detail={memoryErrorText(detail.error)}>
        <Button onClick={() => void detail.refetch()}>{t('重试')}</Button>
      </Message>
    )
  }
  return (
    <Inspector title={t('记忆')} onClose={onClose}>
      {content()}
    </Inspector>
  )
}

/** 列表里已经读到的那一份：先显示它，不用等。 */
function listed(client: QueryClient, id: string): GetMemoryResponse | undefined {
  interface Page {
    memories: MemoryRecord[]
  }
  for (const method of [MemoryService.method.searchMemories, PeopleService.method.listPersonMemories]) {
    for (const [, data] of client.getQueriesData<Page | InfiniteData<Page>>({ queryKey: scopeKey(method) })) {
      const pages = data === undefined ? [] : 'pages' in data ? data.pages : [data]
      const memory = pages.flatMap((page) => page.memories).find((candidate) => candidate.id === id)
      if (memory) return create(GetMemoryResponseSchema, { memory })
    }
  }
  return undefined
}

function Message({ icon: Icon, title, detail, children }: { icon: LucideIcon; title: string; detail: string; children?: ReactNode }) {
  return (
    <div role="alert" className="flex flex-col items-center gap-1.5 py-10 text-center">
      <Icon className="icon-20 text-faint-foreground" strokeWidth={1.6} aria-hidden />
      <p className="text-headline">{title}</p>
      <p className="text-callout text-muted-foreground">{detail}</p>
      {children ? <div className="mt-2">{children}</div> : null}
    </div>
  )
}

function MemoryDetail({ memory, notice, onEdit, onClose }: Omit<MemoryInspectorProps, 'memoryId'> & { memory: MemoryRecord }) {
  const client = useQueryClient()
  const write = useMutation({
    // 界面上不自己改数，成功与否都以 Hub 里的内容为准：重读完才算结束。
    mutationFn: async (request: () => Promise<unknown>) => {
      await request()
      await invalidate(client, MemoryService)
    },
    onError: () => void invalidate(client, MemoryService),
  })
  const deletion = useDeletion(memory.id, onClose)
  const busy = write.isPending || deletion.preparing
  const active = memory.status === MemoryStatus.ACTIVE
  const { id } = memory

  return (
    <>
      <div className="flex flex-col gap-3.5">
        <div className="flex flex-col gap-2">
          <p className="flex items-baseline gap-2 text-sub text-muted-foreground">
            <span className="min-w-0 wrap-anywhere">{memoryLocation(memory)}</span>
            {active ? null : <TagChip>{memoryStatusName(memory.status)}</TagChip>}
          </p>
          <p className="text-title3 leading-normal wrap-anywhere whitespace-pre-line select-text">{memory.text}</p>
        </div>
        <div className="flex flex-wrap items-center gap-2">
          <Button disabled={busy || !active} onClick={() => onEdit(memory)}>
            {t('编辑')}
          </Button>
          <Tooltip content={t('确认这条记忆是对的。确认过的记忆，Amai 不会自动改写、合并、撤下或删除。')}>
            <Button disabled={busy || !active || memory.confirmTime !== undefined} onClick={() => write.mutate(() => call(MemoryService.method.confirmMemory, { id }))}>
              {t('确认')}
            </Button>
          </Tooltip>
          <Menu>
            <Tooltip content={t('撤下或删除这条记忆')}>
              <MenuTrigger asChild>
                <Button disabled={busy}>
                  {t('更多')}
                  <ChevronDown className="icon-12" aria-hidden />
                </Button>
              </MenuTrigger>
            </Tooltip>
            <MenuContent>
              <MenuItem
                disabled={!active}
                title={t('这条记忆不再有效：不再出现在记忆里，历史版本保留。')}
                onSelect={() => write.mutate(() => call(MemoryService.method.retireMemory, { id }))}
              >
                {t('撤下')}
              </MenuItem>
              <MenuSeparator />
              <MenuItem destructive onSelect={deletion.begin}>
                {t('删除…')}
              </MenuItem>
            </MenuContent>
          </Menu>
          {busy ? <Spinner /> : null}
        </div>
        {write.error ? <InlineError error={memoryErrorText(write.error)} /> : null}
        {notice && write.isIdle ? (
          <QuietNotice icon={Info} className="px-0">
            {notice}
          </QuietNotice>
        ) : null}
        <Protection memory={memory} />
      </div>
      <hr className="border-border" />
      <RelatedPeople memory={memory} />
      <InspectorSection title={t('证据')}>
        <Evidence memoryId={id} />
      </InspectorSection>
      <InspectorSection title={t('详细信息')}>
        <Details memory={memory} disabled={busy} onLevel={(level) => write.mutate(() => call(MemoryService.method.setMemoryPrivacy, { id, level }))} />
      </InspectorSection>
      <History memoryId={id} />
      {deletion.dialog}
    </>
  )
}

/** 删除分两步：先读出会一并删除多少旧条目与历史版本，用户确认之后才删除。 */
function useDeletion(memoryId: string, onDeleted: () => void): { begin: () => void; preparing: boolean; dialog: ReactNode } {
  const client = useQueryClient()
  const [confirming, setConfirming] = useState(false)
  const extent = useMutation({
    mutationFn: async () => {
      const { memories } = await call(MemoryService.method.listMergedMemories, { id: memoryId })
      const histories = await Promise.all([memoryId, ...memories.map(({ id }) => id)].map((id) => call(MemoryService.method.listMemoryRevisions, { id })))
      return { merged: memories.length, revisions: histories.reduce((total, { revisions }) => total + revisions.length, 0) }
    },
    // 读不出来时不给数字，删除仍然可以确认。
    onSettled: () => setConfirming(true),
  })
  const remove = useMutation({
    mutationFn: () => call(MemoryService.method.deleteMemory, { id: memoryId }),
    onSuccess: () => {
      onDeleted()
      void invalidate(client, MemoryService)
    },
  })
  return {
    begin: () => {
      remove.reset()
      extent.mutate()
    },
    preparing: extent.isPending,
    dialog: (
      <ConfirmDialog
        open={confirming}
        onOpenChange={setConfirming}
        title={t('删除这条记忆？')}
        description={
          extent.data
            ? t('这条记忆、此前被合并进它的 {0} 条旧条目和 {1} 个历史版本会一起删除，无法恢复。', extent.data.merged, extent.data.revisions)
            : t('这条记忆、此前被合并进它的旧条目和它的全部历史版本会一起删除，无法恢复。')
        }
        confirmLabel={t('删除')}
        destructive
        pending={remove.isPending}
        error={remove.error ? memoryErrorText(remove.error) : undefined}
        onConfirm={() => remove.mutate()}
      />
    ),
  }
}

/** 这条记忆受不受你的保护。完整的解释在悬停提示里。 */
function Protection({ memory }: { memory: MemoryRecord }) {
  const reasons = protectionReasons(memory)
  const Icon = reasons.length > 0 ? Lock : Sparkles
  return (
    <p
      className="flex items-start gap-1.5 text-caption text-muted-foreground"
      title={reasons.length > 0 ? t('Amai 不会自动改写、合并、撤下或删除它。') : t('你编辑或确认之后，它就受你的保护。')}
    >
      <Icon className="relative top-px icon-11" aria-hidden />
      <span>{reasons.length > 0 ? t('受你的保护（{0}）', reasons.join(t('、'))) : t('由 Amai 整理，之后的整理可以改写、合并或撤下它。')}</span>
    </p>
  )
}

function Evidence({ memoryId }: { memoryId: string }) {
  const evidence = useQuery(rpcQuery(EvidenceService.method.listEvidence, { source: { ref: { case: 'memoryId', value: memoryId } } }))
  if (evidence.data) return <EvidenceList links={evidence.data.links} hiddenCount={evidence.data.hiddenCount} />
  if (!evidence.error) return <LoadingState className="py-3" />
  return <InlineError error={t('证据没有读出来：{0}', memoryErrorText(evidence.error))} onRetry={() => void evidence.refetch()} />
}

function Details({ memory, disabled, onLevel }: { memory: MemoryRecord; disabled: boolean; onLevel: (level: MemoryRecord['privacyLevel']) => void }) {
  const updated = toDate(memory.updateTime)
  return (
    <FactList className="gap-2">
      <FactRow label={t('隐私等级')}>
        <span className="flex flex-wrap items-center gap-x-2 gap-y-1">
          <PrivacyLevelMenu
            level={memory.privacyLevel}
            disabled={disabled}
            hint={t('你可以调高或调低。你设定的等级不会再随来源变化；L4 表示绝不发给云端模型，只有你能设定。')}
            onSelect={onLevel}
          />
          <PrivacyBasis basis={memory.privacyBasis} level={memory.privacyLevel} />
        </span>
        <p className="mt-1 text-caption text-faint-foreground">{privacyLevelAudience(memory.privacyLevel)}</p>
      </FactRow>
      {memory.sourceDays.length > 0 ? (
        <FactRow label={t('来源日期')}>
          <span className="tabular-nums select-text">{memory.sourceDays.join(t('、'))}</span>
        </FactRow>
      ) : null}
      {Object.keys(memory.attributes).length > 0 ? (
        <FactRow label={t('结构化字段')}>
          {/* 字段名与值是数据里的原样写法，不随界面语言变化。 */}
          {Object.keys(memory.attributes)
            .toSorted()
            .map((name) => (
              <p key={name} className="wrap-anywhere select-text">{`${name}: ${memory.attributes[name]}`}</p>
            ))}
        </FactRow>
      ) : null}
      <FactRow label={t('由来')}>{originName(memory.origin)}</FactRow>
      {updated ? <FactRow label={t('更新于')}>{formatDateTime(updated)}</FactRow> : null}
    </FactList>
  )
}

function History({ memoryId }: { memoryId: string }) {
  const [open, setOpen] = useState(false)
  const history = useQuery({ ...rpcQuery(MemoryService.method.listMemoryRevisions, { id: memoryId }), enabled: open })
  const content = () => {
    if (history.data) return <Revisions revisions={history.data.revisions} />
    if (!history.error) return <LoadingState className="py-3" />
    return <InlineError error={t('历史版本没有读出来：{0}', memoryErrorText(history.error))} onRetry={() => void history.refetch()} />
  }
  return (
    <InspectorSection
      title={t('历史版本')}
      action={
        <Tooltip content={t('每次修改都会留下修改前的版本，只有你能查看。')}>
          <Button variant="link" size="inline" className="text-caption" aria-expanded={open} onClick={() => setOpen(!open)}>
            {open ? t('收起') : t('查看历史版本')}
          </Button>
        </Tooltip>
      }
    >
      {open ? content() : null}
    </InspectorSection>
  )
}

/** 每一版是修改之前的内容，时间与写入者是把它替换掉的那次修改。新的在前。 */
function Revisions({ revisions }: { revisions: readonly MemoryRevision[] }) {
  if (revisions.length === 0) return <p className="text-callout text-muted-foreground">{t('这条记忆还没有被修改过。')}</p>
  return (
    <ol className="flex flex-col gap-3">
      {revisions
        .map((revision, index) => (
          <li key={index} className="flex flex-col gap-[3px]">
            <p className="text-callout wrap-anywhere whitespace-pre-line select-text">{revision.text}</p>
            <p className="text-caption text-muted-foreground">
              {t(
                '{0} 被替换（{1}）· 当时在「{2}」· {3}',
                formatDateTime(toDate(revision.changeTime) ?? new Date(0)),
                originName(revision.changedBy),
                revision.section || t('未分小节'),
                memoryStatusName(revision.status),
              )}
            </p>
          </li>
        ))
        .toReversed()}
    </ol>
  )
}
