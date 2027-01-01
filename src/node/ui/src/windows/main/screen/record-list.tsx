/** 有关键词时：一列结果，每条带命中处的摘录。 */
import { memo, useCallback, useMemo } from 'react'
import { AppIcon } from '@/components/app-icon'
import { Highlighted, SelectableRow } from '@/components/list'
import type { ObservationHit } from '@/gen/amai/v1/observation_pb'
import { t, useLocale } from '@/lib/i18n'
import { LIST_ROW, placeList } from './record-layout'
import { RecordPreview, WindowTitle } from './record-preview'
import { RecordScroll } from './record-scroll'
import { appName, excerptText, keywordList, occurrenceText } from './record-text'
import type { Records } from './use-records'

export function RecordList({ records }: { records: Records }) {
  const { hits, criteria } = records
  const words = useMemo(() => keywordList(criteria.keywords), [criteria.keywords])
  const place = useCallback((width: number) => placeList(hits, width), [hits])
  return (
    <RecordScroll records={records} place={place} card>
      {(items) =>
        items.map((item) =>
          item.kind === 'record' ? (
            <RecordRow key={item.key} hit={item.hit} top={item.top} words={words} selected={item.key === records.selection} onToggle={records.toggle} />
          ) : null,
        )
      }
    </RecordScroll>
  )
}

interface RowProps {
  hit: ObservationHit
  top: number
  words: readonly string[]
  selected: boolean
  onToggle: (id: string) => void
}

const RecordRow = memo(function RecordRow({ hit, top, words, selected, onToggle }: RowProps) {
  useLocale()
  return (
    <SelectableRow
      compact
      selected={selected}
      data-record={hit.id}
      className="absolute inset-x-0 flex gap-3.5 py-2.5"
      style={{ top, height: LIST_ROW.height }}
      onClick={() => onToggle(hit.id)}
    >
      <RecordPreview hit={hit} width={LIST_ROW.previewWidth} height={LIST_ROW.previewHeight} />
      <span className="flex min-w-0 flex-1 flex-col gap-[3px] text-callout">
        <span className="flex items-center gap-[5px]">
          <AppIcon appId={hit.bundleId} size={14} />
          <span className="max-w-1/2 shrink-0 truncate font-medium">{appName(hit)}</span>
          <WindowTitle className="text-muted-foreground" title={hit.windowTitle ?? ''} />
        </span>
        <span className="text-caption text-muted-foreground tabular-nums">
          {occurrenceText(hit)}
          {hit.count > 1 ? ` · ${t('{0} 次', hit.count)}` : null}
        </span>
        {hit.excerpt === '' ? (
          <span className="text-faint-foreground">{t('没有屏幕文字')}</span>
        ) : (
          <span className="line-clamp-3">
            <Highlighted text={excerptText(hit.excerpt)} words={words} />
          </span>
        )}
      </span>
    </SelectableRow>
  )
})
