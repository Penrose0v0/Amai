/**
 * 「记忆」页：Amai 从你的活动里了解到了什么。
 *
 * 顶部一排分类，缺省是综合；内容按分类各自的性质排成卡片（category-layouts.tsx，社交按人物，在 people/ 里）。
 * 点一条记忆，右侧打开详情；点一个人，人物页盖住列表。搜索总是在全部分类里找，当前分类的排在前面。
 */
import { useIsFetching } from '@tanstack/react-query'
import { CircleEllipsis, Plus, type LucideIcon } from 'lucide-react'
import { Activity, useEffect, useEffectEvent, useMemo, useRef, useState, type ReactNode } from 'react'
import { PageBar } from '@/components/layout'
import { TabStrip } from '@/components/tab-strip'
import { ToolbarButton } from '@/components/toolbar'
import { Spinner } from '@/components/ui/feedback'
import { Menu, MenuContent, MenuItem, MenuTrigger } from '@/components/ui/menu'
import { MemoryService } from '@/gen/amai/v1/memory_pb'
import type { MemoryRecord } from '@/gen/amai/v1/records_pb'
import { t } from '@/lib/i18n'
import { hasOpenLayer, moveSelection, useArrowKeys } from '@/lib/list-navigation'
import { categoryName } from '@/lib/memory-categories'
import { isComposing } from '@/lib/platform'
import { scopeKey } from '@/lib/rpc'
import { InspectorLayout, PageActions, useDestination, useMainWindow, usePage } from '../frame'
import { MemoryBoardContext, type MemoryBoard } from './board'
import { findRow, memoryRows } from './board-scroll'
import { useMemoryExport } from './export-dialog'
import { MemoryEditor } from './memory-editor'
import { MemoryInspector } from './memory-inspector'
import { MemoryList } from './memory-list'
import { CATEGORIES, isCategory, type MemoryCategory } from './organizer'
import { NewPersonDialog, PersonInspector } from './people'

interface View {
  category: MemoryCategory
  /** 社交分类里打开着的人物页。 */
  personId?: string
  selectedId?: string
  expanded: ReadonlySet<string>
}

/** 浏览一个分类。换了分类、从人物页回来时收起详情：它说的是那里的内容。已经在看这个分类时什么都不变。 */
function browse(view: View, category: MemoryCategory): View {
  if (category !== view.category) return { category, expanded: new Set() }
  return view.personId ? { category, expanded: view.expanded } : view
}

type Editing = { kind: 'new-memory' } | { kind: 'memory'; memory: MemoryRecord } | { kind: 'new-person' }

export default function MemoriesPage() {
  const { keywords, submission } = usePage()
  const { open } = useMainWindow()
  const [view, setView] = useState<View>({ category: 'general', expanded: new Set() })
  const [editing, setEditing] = useState<Editing>()
  /** 新建时发现已经有一条相同的：选中的就是它，在详情里说明。 */
  const [duplicate, setDuplicate] = useState<string>()
  const memoryExport = useMemoryExport()
  const { category, personId, selectedId, expanded } = view

  // 提交了关键词（没有改、只是又按了一次回车也算）：结果在列表里，人物页让开。清空关键词时人物页留着。
  const [handled, setHandled] = useState(submission)
  if (submission !== handled) {
    setHandled(submission)
    if (keywords) setView(browse(view, category))
  }

  useDestination('memories', ({ category: to, memoryId, personId: person }) =>
    setView((current) => {
      if (person) return { ...browse(current, 'social'), personId: person, selectedId: memoryId }
      // 认不出的分类按缺省的综合。
      const next = to === undefined ? current : browse(current, isCategory(to) ? to : 'general')
      return memoryId ? { ...next, selectedId: memoryId } : next
    }),
  )

  const board = useMemo<MemoryBoard>(
    () => ({
      selectedId,
      select: (memoryId) => {
        setDuplicate(undefined)
        setView((current) => ({ ...current, selectedId: memoryId }))
      },
      openPerson: (person) => {
        // 从别的分类过来时，那里的关键词不带到社交分类里；在社交分类里搜到的人，返回时还回到结果。
        if (category !== 'social') open('memories', { personId: person })
        else setView((current) => ({ ...current, personId: person, selectedId: undefined }))
      },
      isExpanded: (key) => expanded.has(key),
      toggle: (key) => setView((current) => ({ ...current, expanded: toggled(current.expanded, key) })),
    }),
    [category, selectedId, expanded, open],
  )
  const closeMemory = () => board.select(undefined)
  const closePerson = () => setView((current) => ({ ...current, personId: undefined, selectedId: undefined }))

  const listArea = useRef<HTMLDivElement>(null)
  const personArea = useRef<HTMLDivElement>(null)
  useArrowKeys((direction) => {
    const area = personArea.current ?? listArea.current
    const ids = area ? memoryRows(area).map((row) => row.dataset.memoryId) : []
    const target = moveSelection(ids, selectedId, direction === 'previous' || direction === 'up' ? -1 : 1)
    if (target !== undefined) board.select(target)
    return target !== undefined
  })

  // 焦点跟着选择走：停在上一条的话，按空格打开的就不是正看着的这一条。关掉详情之后回到它原来的那一条上。
  const lastSelected = useRef(selectedId)
  useEffect(() => {
    const target = selectedId ?? lastSelected.current
    lastSelected.current = selectedId
    const area = personArea.current ?? listArea.current
    if (target === undefined || !area) return
    if (document.activeElement === document.body || area.contains(document.activeElement)) findRow(area, target)?.focus({ preventScroll: true })
  }, [selectedId])

  // 详情开着时 Esc 先关详情（components/inspector.tsx），再按一次才离开人物页。
  const leavePerson = useEffectEvent((event: KeyboardEvent) => {
    if (event.key !== 'Escape' || event.defaultPrevented || isComposing(event) || !personId || selectedId || hasOpenLayer()) return
    event.preventDefault()
    closePerson()
  })
  useEffect(() => {
    const onKeyDown = (event: KeyboardEvent) => leavePerson(event)
    window.addEventListener('keydown', onKeyDown)
    return () => window.removeEventListener('keydown', onKeyDown)
  }, [])

  const exists = selectedId !== undefined && duplicate === selectedId
  return (
    <MemoryBoardContext value={board}>
      <InspectorLayout
        panel={
          selectedId ? (
            <MemoryInspector
              key={exists ? `${selectedId} exists` : selectedId}
              memoryId={selectedId}
              notice={exists ? t('同一分类里已经有一条文字完全相同的记忆，没有新建；已为你选中它。') : undefined}
              onEdit={(memory) => setEditing({ kind: 'memory', memory })}
              onClose={closeMemory}
            />
          ) : null
        }
        onCollapse={closeMemory}
      >
        <PageActions>
          {category === 'social' ? (
            <ToolbarMenu icon={Plus} label={t('新建')} hint={t('新建一条记忆或一份人物档案')}>
              <MenuItem onSelect={() => setEditing({ kind: 'new-memory' })}>{t('新建记忆')}</MenuItem>
              <MenuItem onSelect={() => setEditing({ kind: 'new-person' })}>{t('新建人物')}</MenuItem>
            </ToolbarMenu>
          ) : (
            <ToolbarButton icon={Plus} label={t('新建记忆')} hint={t('写一条你自己的记忆')} onClick={() => setEditing({ kind: 'new-memory' })} />
          )}
          <ToolbarMenu icon={CircleEllipsis} label={t('更多')} hint={t('更多操作')}>
            <MenuItem onSelect={() => memoryExport.start('markdown')}>{t('导出为 Markdown…')}</MenuItem>
            <MenuItem onSelect={() => memoryExport.start('json')}>{t('导出为 JSON…')}</MenuItem>
          </ToolbarMenu>
        </PageActions>
        <PageBar>
          <TabStrip
            aria-label={t('分类')}
            items={CATEGORIES.map((value) => ({ value, label: categoryName(value) }))}
            value={category}
            onValueChange={(next) => setView((current) => browse(current, next))}
          />
          <Reloading />
        </PageBar>
        {/* 人物页盖着的时候，列表留在原处：返回时还在原来滚到的位置。 */}
        <Activity mode={personId ? 'hidden' : 'visible'}>
          <div ref={listArea} className="flex min-h-0 flex-1 flex-col">
            <MemoryList
              key={keywords ? `search ${keywords}` : category}
              category={category}
              keywords={keywords}
              onCreate={() => setEditing({ kind: 'new-memory' })}
              onCreatePerson={() => setEditing({ kind: 'new-person' })}
            />
          </div>
        </Activity>
        {personId ? (
          <div ref={personArea} className="flex min-h-0 flex-1 flex-col">
            <PersonInspector key={personId} personId={personId} onClose={closePerson} />
          </div>
        ) : null}
      </InspectorLayout>
      {editing?.kind === 'new-memory' ? (
        <MemoryEditor
          category={category}
          onClose={() => setEditing(undefined)}
          onCreated={({ id, category: into, alreadyExisted }) => {
            setDuplicate(alreadyExisted ? id : undefined)
            // 在人物页上写的社交记忆：人物页留着，右边就是刚写的这一条，可以接着关联。
            open('memories', { category: into, memoryId: id, ...(personId && into === 'social' ? { personId } : {}) })
          }}
        />
      ) : null}
      {editing?.kind === 'memory' ? <MemoryEditor category={editing.memory.category} memory={editing.memory} onClose={() => setEditing(undefined)} /> : null}
      {editing?.kind === 'new-person' ? (
        <NewPersonDialog
          onClose={(createdId) => {
            setEditing(undefined)
            if (createdId) board.openPerson(createdId)
          }}
        />
      ) : null}
      {memoryExport.dialog}
    </MemoryBoardContext>
  )
}

function toggled(keys: ReadonlySet<string>, key: string): ReadonlySet<string> {
  const next = new Set(keys)
  if (!next.delete(key)) next.add(key)
  return next
}

function ToolbarMenu({ icon, label, hint, children }: { icon: LucideIcon; label: string; hint: string; children: ReactNode }) {
  return (
    <Menu>
      <MenuTrigger asChild>
        <ToolbarButton menu icon={icon} label={label} hint={hint} />
      </MenuTrigger>
      <MenuContent align="end">{children}</MenuContent>
    </Menu>
  )
}

/** 正在重读已经显示着的内容。很快读完时不出现。 */
function Reloading() {
  const count = useIsFetching({ queryKey: scopeKey(MemoryService.method.searchMemories), predicate: ({ state }) => state.data !== undefined })
  return count > 0 ? <Spinner className="[animation:spin_0.9s_linear_infinite,appear_120ms_300ms_backwards]" aria-label={t('正在读取…')} /> : null
}
