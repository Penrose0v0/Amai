/**
 * 一条记忆或一份人物档案依据的活动与屏幕记录。来源已被删除或过期的照样列出，写明原因；还在的可以跳过去看。
 *
 * 关联（`links`）由使用处读出：记忆用 ListEvidence，人物用 ListPersonSources。
 */
import { useQuery } from '@tanstack/react-query'
import { useState, type ReactNode } from 'react'
import { TagChip } from '@/components/list'
import { InlineError, LoadingState } from '@/components/states'
import { Button } from '@/components/ui/button'
import { Tooltip } from '@/components/ui/feedback'
import { EvidenceService, type EvidenceDescription } from '@/gen/amai/v1/evidence_pb'
import { EvidenceRole, EvidenceState, type EvidenceLink } from '@/gen/amai/v1/records_pb'
import { formatDateTime, formatDateTimeRange, formatDateTimeSeconds, toDate } from '@/lib/format'
import { t } from '@/lib/i18n'
import { rpcQuery } from '@/lib/rpc'
import { useMainWindow } from '../frame'
import { memoryErrorText } from './labels'

/** 一次读出描述的条数。Hub 一次最多描述 500 条；这么长的列表也不该一次排出来。 */
const PAGE = 100

export function EvidenceList({ links, hiddenCount = 0 }: { links: readonly EvidenceLink[]; hiddenCount?: number }) {
  const [pages, setPages] = useState(1)
  if (links.length === 0) {
    return <p className="text-callout text-muted-foreground">{t('没有记录来源关联。从旧的 Markdown 记忆导入的条目只有来源日期。')}</p>
  }
  return (
    <>
      {Array.from({ length: pages }, (_, page) => (
        <EvidencePage key={page} links={links.slice(page * PAGE, (page + 1) * PAGE)} />
      ))}
      {links.length > pages * PAGE ? (
        <Button variant="link" size="inline" className="self-start text-callout" onClick={() => setPages(pages + 1)}>
          {t('加载更多')}
        </Button>
      ) : null}
      {hiddenCount > 0 ? <p className="text-caption text-muted-foreground">{t('另有 {0} 条证据没有显示。', hiddenCount)}</p> : null}
    </>
  )
}

function EvidencePage({ links }: { links: readonly EvidenceLink[] }) {
  // 已经失效的关联没有终点可读。
  const targets = links.flatMap(({ state, target }) => (state === EvidenceState.VALID && target ? [target] : []))
  const described = useQuery({ ...rpcQuery(EvidenceService.method.describeEvidence, { targets }), enabled: targets.length > 0 })
  if (targets.length > 0 && !described.data) {
    if (!described.error) return <LoadingState className="py-3" />
    return <InlineError error={t('证据没有读出来：{0}', memoryErrorText(described.error))} onRetry={() => void described.refetch()} />
  }
  // 描述与请求的终点一一对应。
  const descriptions = new Map(targets.map((target, index) => [target, described.data?.items[index]?.description]))
  return (
    <ul className="flex flex-col gap-2.5">
      {links.map((link, index) => (
        <EvidenceItem key={index} link={link} description={link.target && descriptions.get(link.target)} />
      ))}
    </ul>
  )
}

function EvidenceItem({ link, description }: { link: EvidenceLink; description: EvidenceDescription | undefined }) {
  const { open } = useMainWindow()
  const { title, details, onOpen } = describe(link, description, open)
  const state = stateName(link.state)
  return (
    <li className="flex items-baseline gap-2.5">
      <div className="flex min-w-0 flex-1 flex-col gap-[3px]">
        <div className="flex flex-wrap items-baseline gap-1.5 text-caption font-medium">
          <span>{targetName(link)}</span>
          <TagChip>{link.role === EvidenceRole.KEY ? t('关键证据') : t('覆盖范围')}</TagChip>
          {state ? <span className="text-warning">{state}</span> : null}
        </div>
        {title ? <p className="line-clamp-3 text-callout wrap-anywhere select-text">{title}</p> : null}
        {details}
      </div>
      {onOpen ? (
        <Tooltip content={t('跳到这条证据')}>
          <Button variant="link" size="inline" className="text-callout" aria-label={`${t('查看')}: ${title}`} onClick={onOpen}>
            {t('查看')}
          </Button>
        </Tooltip>
      ) : null}
    </li>
  )
}

interface Described {
  title?: string
  details: ReactNode
  onOpen?: () => void
}

function describe(link: EvidenceLink, description: EvidenceDescription | undefined, open: ReturnType<typeof useMainWindow>['open']): Described {
  if (link.state === EvidenceState.SOURCE_DELETED) return { details: <Detail>{t('它依据的内容已被你删除，这里只留下了关联的记录。')}</Detail> }
  if (link.state === EvidenceState.SOURCE_EXPIRED) return { details: <Detail>{t('它依据的内容已超过保留期限，这里只留下了关联的记录。')}</Detail> }
  const found = description?.description
  switch (found?.case) {
    case 'activity': {
      const { id, day, title, startTime, endTime } = found.value
      const [start, end] = [toDate(startTime), toDate(endTime)]
      return {
        title: title || t('（没有标题）'),
        details: start && end ? <Detail>{end > start ? formatDateTimeRange(start, end) : formatDateTime(start)}</Detail> : null,
        onOpen: () => open('activity', { day, activityId: id }),
      }
    }
    case 'observation': {
      const { id, appName, windowTitle, wallTime, excerpt } = found.value
      const at = toDate(wallTime)
      return {
        title: windowName(appName, windowTitle),
        details: (
          <>
            {at ? <Detail>{formatDateTimeSeconds(at)}</Detail> : null}
            {excerpt ? <Detail className="line-clamp-2">{excerpt}</Detail> : null}
          </>
        ),
        ...(at ? { onOpen: () => open('screen', { observationId: id, at }) } : {}),
      }
    }
    case 'block': {
      const { text, observationId, appName, windowTitle, wallTime } = found.value
      const at = toDate(wallTime)
      if (!at) return { title: text, details: <Detail>{t('这段文字已经不在任何一条屏幕记录里。')}</Detail> }
      return {
        title: text,
        details: <Detail>{`${windowName(appName, windowTitle)} · ${formatDateTimeSeconds(at)}`}</Detail>,
        ...(observationId ? { onOpen: () => open('screen', { observationId, at }) } : {}),
      }
    }
    default:
      return { details: <Detail>{t('找不到这条证据，它可能刚被删除。')}</Detail> }
  }
}

function Detail({ children, className = '' }: { children: ReactNode; className?: string }) {
  return <p className={`text-caption wrap-anywhere text-muted-foreground tabular-nums ${className}`}>{children}</p>
}

function windowName(app: string | undefined, title: string | undefined): string {
  const name = app || t('未知应用')
  return title ? `${name} — ${title}` : name
}

function targetName({ target }: EvidenceLink): string {
  switch (target?.target.case) {
    case 'activityId':
      return t('活动')
    case 'observationId':
      return t('屏幕记录')
    default:
      return t('屏幕文字片段')
  }
}

function stateName(state: EvidenceState): string | undefined {
  switch (state) {
    case EvidenceState.SOURCE_DELETED:
      return t('来源已删除')
    case EvidenceState.SOURCE_EXPIRED:
      return t('来源已过期')
    default:
      return undefined
  }
}
