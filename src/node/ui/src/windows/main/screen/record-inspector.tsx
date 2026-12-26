/** 一条屏幕记录的详情：截图、应用与窗口、按阅读顺序排列的屏幕文字，以及它们各自的隐私等级。 */
import { keepPreviousData, useMutation, useQuery } from '@tanstack/react-query'
import { ChevronDown, Trash2 } from 'lucide-react'
import { useDeferredValue, useState, type ReactNode } from 'react'
import { AppIcon } from '@/components/app-icon'
import { Inspector, InspectorSection } from '@/components/inspector'
import { DisclosureLine } from '@/components/list'
import { Screenshot } from '@/components/observation-image'
import { PrivacyBasis, PrivacyLegend, PrivacyLevelMenu, PrivacyLevelMenuContent } from '@/components/privacy'
import { EmptyState, ErrorState, InlineError, LoadingState } from '@/components/states'
import { Button } from '@/components/ui/button'
import { Tooltip } from '@/components/ui/feedback'
import { Menu, MenuTrigger, Popover, PopoverContent, PopoverTrigger } from '@/components/ui/menu'
import { PrivacyLevel } from '@/gen/amai/v1/common_pb'
import { ContextField, ObservationService, type ObservationBlock, type ObservationDetail, type ObservationHit } from '@/gen/amai/v1/observation_pb'
import { errorText, isNotFound } from '@/lib/errors'
import { formatLongDateTime, toDate } from '@/lib/format'
import { t } from '@/lib/i18n'
import { IMAGE_HEIGHT } from '@/lib/images'
import { call, rpcQuery } from '@/lib/rpc'
import { appName, occurrenceSpan, occurrenceText, recordNotes, technicalFacts } from './record-text'

interface RecordInspectorProps {
  id: string
  /** 这一条在检索结果里的那一行；从证据跳来时可能没有。 */
  hit: ObservationHit | undefined
  onClose: () => void
  onErase: () => void
}

export function RecordInspector({ id, hit, onClose, onErase }: RecordInspectorProps) {
  const query = useQuery({
    ...rpcQuery(ObservationService.method.getObservation, { id }),
    // 每次打开都重新读：推迟的文字识别可能已经补上，等级也可能在别处改过。
    staleTime: 0,
    gcTime: 0,
    // 用方向键一条条看过去时，下一条读到之前先留着这一条，不闪空白。
    placeholderData: keepPreviousData,
  })
  const detail = query.data?.observation
  return (
    <Inspector key={query.isError ? id : detail?.id} title={t('屏幕记录')} onClose={onClose}>
      {query.isError ? (
        isNotFound(query.error) ? (
          <EmptyState icon={Trash2} title={t('这条屏幕记录已不存在')} description={t('它可能已被删除，或者超过了保留期限。')} />
        ) : (
          <ErrorState title={t('无法读取这条屏幕记录')} error={query.error} onRetry={() => void query.refetch()} />
        )
      ) : detail ? (
        <RecordDetail detail={detail} hit={hit?.id === detail.id ? hit : undefined} reload={() => query.refetch()} onErase={onErase} />
      ) : (
        <LoadingState />
      )}
    </Inspector>
  )
}

/** 改哪一处的等级。 */
type LevelTarget = { block: bigint } | { field: ContextField } | 'everything'

function writeLevel(observationId: string, target: LevelTarget, level: PrivacyLevel): Promise<unknown> {
  if (target === 'everything') return call(ObservationService.method.setObservationPrivacy, { observationId, level })
  if ('block' in target) return call(ObservationService.method.setBlockPrivacy, { blockIds: [target.block], level })
  return call(ObservationService.method.setContextPrivacy, { observationId, field: target.field, level })
}

interface RecordDetailProps {
  detail: ObservationDetail
  hit: ObservationHit | undefined
  reload: () => Promise<unknown>
  onErase: () => void
}

function RecordDetail({ detail, hit, reload, onErase }: RecordDetailProps) {
  const change = useMutation({
    mutationFn: ({ target, level }: { target: LevelTarget; level: PrivacyLevel }) => writeLevel(detail.id, target, level),
    // 不在界面上自己改数：成功与否，显示的都是 Hub 里的等级与由来。读到之前菜单一直停用。
    onSettled: reload,
  })
  const setLevel = (target: LevelTarget) => (level: PrivacyLevel) => change.mutate({ target, level })
  const name = appName(detail)
  const at = toDate(detail.wallTime)
  const notes = recordNotes(detail)
  return (
    <>
      <div className="flex flex-col gap-3.5 border-b border-border pb-5">
        <Screenshot id={detail.id} maxHeight={IMAGE_HEIGHT.full} alt={detail.windowTitle || name} />
        <header className="flex flex-col gap-1 text-callout text-muted-foreground">
          <h3 className="flex items-center gap-[7px] text-title3 font-semibold text-foreground">
            <AppIcon appId={detail.bundleId} size={20} />
            <span className="line-clamp-2">{name}</span>
          </h3>
          {detail.windowTitle ? <p className="line-clamp-3 wrap-anywhere select-text">{detail.windowTitle}</p> : null}
          {at ? <p className="tabular-nums">{formatLongDateTime(at)}</p> : null}
          {hit && occurrenceSpan(hit) ? <p>{t('同样的内容在 {0} 之间出现了 {1} 次，这里显示的是最近的一次。', occurrenceText(hit), hit.count)}</p> : null}
        </header>
        {notes.length > 0 ? (
          <div className="flex flex-col gap-1 text-callout text-muted-foreground">
            {notes.map((note) => (
              <p key={note}>{note}</p>
            ))}
          </div>
        ) : null}
        <Tooltip content={t('删除这条屏幕记录所在的时间段')}>
          <Button variant="destructive" className="self-start" onClick={onErase}>
            {t('删除…')}
          </Button>
        </Tooltip>
        {change.isError ? <InlineError error={t('等级没有修改：{0}', errorText(change.error))} /> : null}
      </div>
      <ScreenText blocks={detail.blocks} disabled={change.isPending} onBlock={(block) => setLevel({ block })} onEverything={setLevel('everything')} />
      <InspectorSection title={t('窗口信息')}>
        <dl className="divide-y divide-border">
          <ContextRow label={t('应用')} value={name} level={detail.appPrivacyLevel} disabled={change.isPending} onSelect={setLevel({ field: ContextField.APP })} />
          {detail.windowTitle === undefined ? null : (
            <ContextRow
              label={t('窗口标题')}
              value={detail.windowTitle}
              level={detail.titlePrivacyLevel}
              disabled={change.isPending}
              onSelect={setLevel({ field: ContextField.TITLE })}
            />
          )}
        </dl>
        <Hint>{t('「用了这个应用」和窗口标题各有自己的等级，都标在「应用 + 窗口标题」这一组上：调整只影响这个应用在这个窗口标题下的记录。')}</Hint>
      </InspectorSection>
      <TechnicalDetails detail={detail} />
    </>
  )
}

function Hint({ children }: { children: ReactNode }) {
  return <p className="text-caption text-muted-foreground">{children}</p>
}

/** 先画出这么多块，其余的在后台补上：一屏文字可能有几百块，打开详情不能等它们。 */
const FIRST_BLOCKS = 40

interface ScreenTextProps {
  blocks: readonly ObservationBlock[]
  disabled: boolean
  onBlock: (id: bigint) => (level: PrivacyLevel) => void
  onEverything: (level: PrivacyLevel) => void
}

function ScreenText({ blocks, disabled, onBlock, onEverything }: ScreenTextProps) {
  const drawn = useDeferredValue(blocks, blocks.slice(0, FIRST_BLOCKS))
  return (
    <InspectorSection
      title={t('屏幕文字（{0} 块）', blocks.length)}
      action={
        <Menu>
          <Tooltip content={t('把这一条的全部内容块、应用和窗口标题设为同一个等级')}>
            <MenuTrigger asChild>
              <Button disabled={disabled}>
                {t('整条设为')}
                <ChevronDown className="icon-12" aria-hidden />
              </Button>
            </MenuTrigger>
          </Tooltip>
          <PrivacyLevelMenuContent onSelect={onEverything} />
        </Menu>
      }
    >
      {/* 用户必须知道的一件事：等级不是标在"这一次截图"上的。 */}
      <Hint>{t('内容块按「应用 + 窗口标题 + 位置」去重。调整一个块的等级，会作用于同一个应用、同一个窗口标题下这段文字的每一次出现，而不只是这一次截图。')}</Hint>
      <Popover>
        <PopoverTrigger asChild>
          <Button variant="link" size="inline" className="self-start text-caption">
            {t('等级说明')}
          </Button>
        </PopoverTrigger>
        <PopoverContent className="w-[400px]">
          <PrivacyLegend />
        </PopoverContent>
      </Popover>
      {blocks.some((block) => block.privacyLevel === PrivacyLevel.UNSPECIFIED) ? (
        <Hint>{t('未分类是内容刚保存时的正常状态：它不会开放给助手和外部 Agent（MCP 客户端等），Amai 自己的记忆生成会处理它，并在整理时标上等级。')}</Hint>
      ) : null}
      {blocks.length > 0 ? (
        <ul className="divide-y divide-border">
          {drawn.map((block) => (
            <li key={block.id} className="flex items-baseline gap-2.5 py-1.5 text-callout">
              <p className="min-w-0 flex-1 wrap-anywhere whitespace-pre-wrap select-text">{block.text}</p>
              <div className="flex shrink-0 flex-col items-end gap-0.5">
                <PrivacyLevelMenu level={block.privacyLevel} disabled={disabled} onSelect={onBlock(block.id)} />
                <PrivacyBasis basis={block.privacyBasis} level={block.privacyLevel} />
              </div>
            </li>
          ))}
        </ul>
      ) : null}
    </InspectorSection>
  )
}

interface ContextRowProps {
  label: string
  value: string
  level: PrivacyLevel
  disabled: boolean
  onSelect: (level: PrivacyLevel) => void
}

function ContextRow({ label, value, level, disabled, onSelect }: ContextRowProps) {
  return (
    <div className="flex items-baseline gap-2.5 py-[7px] text-callout">
      <dt className="w-16 shrink-0 text-muted-foreground">{label}</dt>
      <dd className="line-clamp-3 min-w-0 flex-1 wrap-anywhere select-text">{value}</dd>
      <dd className="shrink-0">
        <PrivacyLevelMenu level={level} disabled={disabled} onSelect={onSelect} label={label} />
      </dd>
    </div>
  )
}

/** 识别状态、辅助功能、标识等：排查与反馈问题时有用，平时不需要看，所以默认收起。 */
function TechnicalDetails({ detail }: { detail: ObservationDetail }) {
  const [expanded, setExpanded] = useState(false)
  return (
    <section className="flex flex-col gap-2">
      <DisclosureLine expanded={expanded} className="-ml-2.5 self-start py-0 font-semibold" onClick={() => setExpanded(!expanded)}>
        {t('技术细节')}
      </DisclosureLine>
      {expanded ? (
        <>
          <dl className="flex flex-col gap-1.5 text-caption">
            {technicalFacts(detail).map(({ label, value }) => (
              <div key={label} className="flex items-baseline gap-2.5">
                <dt className="w-24 shrink-0 text-muted-foreground">{label}</dt>
                <dd className="min-w-0 flex-1 font-mono wrap-anywhere select-text">{value}</dd>
              </div>
            ))}
          </dl>
          {detail.axBlocks.length > 0 ? <AccessibilityText blocks={detail.axBlocks} /> : null}
        </>
      ) : null}
    </section>
  )
}

function AccessibilityText({ blocks }: { blocks: readonly ObservationBlock[] }) {
  const drawn = useDeferredValue(blocks, blocks.slice(0, FIRST_BLOCKS))
  return (
    <div className="flex flex-col gap-1 pt-1 text-caption">
      <h4 className="font-semibold text-muted-foreground">{t('辅助功能读到的文字（{0} 块）', blocks.length)}</h4>
      <Hint>{t('来自应用的界面结构，可能包括屏幕上看不到的部分。')}</Hint>
      <ul className="flex flex-col gap-1">
        {drawn.map((block) => (
          <li key={block.id} className="flex items-baseline gap-2">
            <p className="min-w-0 flex-1 wrap-anywhere whitespace-pre-wrap select-text">{block.text}</p>
            {block.role ? <span className="shrink-0 font-mono text-faint-foreground">{block.role}</span> : null}
          </li>
        ))}
      </ul>
    </div>
  )
}
