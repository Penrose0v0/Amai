/** 活动页：你做了什么。一天一页，搜索时换成全部日期里符合的活动。 */
import { CircleEllipsis, SquarePen } from 'lucide-react'
import { Activity, useState, type ReactNode } from 'react'
import { ToolbarButton } from '@/components/toolbar'
import { Menu, MenuContent, MenuItem, MenuSeparator, MenuTrigger } from '@/components/ui/menu'
import type { NoteRecord } from '@/gen/amai/v1/note_pb'
import type { ActivityRecord } from '@/gen/amai/v1/records_pb'
import { parseDay } from '@/lib/format'
import { t } from '@/lib/i18n'
import { InspectorLayout, PageActions, useDestination, useMainWindow, usePage } from '../frame'
import { useMemoryExport } from '../memories/export-dialog'
import { activityItem, eraseRange, noteItem, useDay, useToday, type DayContent, type DayItem } from './day'
import { DayView, rowOf } from './day-view'
import { ActivityDetails, MissingDetails, NoteDetails } from './details'
import { ActivityEditor, NoteEditor } from './editors'
import { SearchResults } from './search-results'

interface Selection {
  item: DayItem
  /** 从别处跳来看这一条：它不在时要说明，而不是当作没有选择。 */
  isWanted?: boolean
}

/** 打开着的编辑对话框。记录是打开时的那一份：编辑期间列表重读，不影响正在写的内容。 */
type Editor = { activity: ActivityRecord } | { day: string; note?: NoteRecord }

export default function ActivityPage() {
  const { keywords } = usePage()
  const { beginErase } = useMainWindow()
  const today = useToday()
  const [day, setDay] = useState(today)
  const [selection, setSelection] = useState<Selection>()
  const [notice, setNotice] = useState<string>()
  const [editor, setEditor] = useState<Editor>()
  const memoryExport = useMemoryExport()
  const reading = useDay(day, today)
  const isSearching = keywords !== ''

  const select = (item: DayItem | undefined) => {
    setSelection(item && { item })
    setNotice(undefined)
  }
  const go = (next: string) => {
    if (next === day) return
    setDay(next)
    select(undefined)
  }
  useDestination('activity', ({ day: target, activityId }) => {
    if (target && parseDay(target)) go(target)
    if (activityId) setSelection({ item: activityItem(activityId), isWanted: true })
  })

  const content = reading.isLoading ? undefined : reading.content
  const found = selection && content && find(content, selection.item)
  const closeDetails = () => {
    // 焦点在详情里时，关掉之后还给列表里的那一行。
    if (selection && document.activeElement?.closest('aside')) rowOf(selection.item)?.focus({ preventScroll: true })
    select(undefined)
  }
  const closeEditor = () => setEditor(undefined)

  let details: ReactNode = null
  if (found) {
    details =
      'activity' in found ? (
        <ActivityDetails
          key={selection.item}
          {...found}
          onSelect={(item) => {
            // 点的那个链接随着这一栏的内容换掉了：焦点放到列表里的那一行。
            rowOf(item)?.focus({ preventScroll: true })
            select(item)
          }}
          onClose={closeDetails}
          onEdit={() => setEditor({ activity: found.activity })}
        />
      ) : (
        <NoteDetails key={selection.item} note={found.note} onClose={closeDetails} onEdit={() => setEditor({ day, note: found.note })} />
      )
  } else if (content && selection?.isWanted) {
    details = <MissingDetails onClose={closeDetails} />
  }

  return (
    <InspectorLayout panel={isSearching ? null : details}>
      <PageActions>
        <ToolbarButton icon={SquarePen} label={t('新建笔记')} hint={t('为这一天写一条笔记')} disabled={isSearching} onClick={() => setEditor({ day })} />
        <Menu>
          <MenuTrigger asChild>
            <ToolbarButton icon={CircleEllipsis} label={t('更多')} hint={t('更多操作')} menu />
          </MenuTrigger>
          <MenuContent align="end">
            <MenuItem onSelect={() => beginErase(eraseRange(day))}>{t('删除时间段…')}</MenuItem>
            <MenuSeparator />
            <MenuItem onSelect={() => memoryExport.start('markdown')}>{t('导出为 Markdown…')}</MenuItem>
            <MenuItem onSelect={() => memoryExport.start('json')}>{t('导出为 JSON…')}</MenuItem>
          </MenuContent>
        </Menu>
      </PageActions>
      {/* 搜索时只是藏起来：清空关键词之后，日期、选中的内容与滚动位置都还在。 */}
      <Activity mode={isSearching ? 'hidden' : 'visible'}>
        <div className="flex min-h-0 flex-1 flex-col">
          <DayView
            day={day}
            today={today}
            reading={reading}
            selected={found && selection?.item}
            notice={notice}
            onGo={go}
            onSelect={select}
            onNewNote={() => setEditor({ day })}
          />
        </div>
      </Activity>
      {isSearching ? <SearchResults keywords={keywords} /> : null}
      {editor && 'activity' in editor ? (
        <ActivityEditor
          activity={editor.activity}
          onClose={closeEditor}
          onSaved={(savedDay) => {
            closeEditor()
            if (savedDay === day) return
            select(undefined)
            setNotice(t('这条活动的开始时间改到了 {0}，已移到那一天。', savedDay))
          }}
        />
      ) : editor ? (
        <NoteEditor
          day={editor.day}
          {...(editor.note ? { note: editor.note } : {})}
          onClose={closeEditor}
          onSaved={(id) => {
            closeEditor()
            select(noteItem(id))
          }}
        />
      ) : null}
      {memoryExport.dialog}
    </InspectorLayout>
  )
}

type Found = { activity: ActivityRecord; concurrent: readonly ActivityRecord[] } | { note: NoteRecord }

/** 选中的那一条现在的内容；不在这一天里时为 undefined。 */
function find({ activities, statistics, digests, notes }: DayContent, item: DayItem): Found | undefined {
  const activity = activities.find(({ id }) => activityItem(id) === item)
  if (activity) {
    const others = statistics.concurrent.get(activity.id) ?? []
    return { activity, concurrent: activities.filter(({ id }) => others.includes(id)) }
  }
  const note = [...digests, ...notes].find(({ id }) => noteItem(id) === item)
  return note && { note }
}
