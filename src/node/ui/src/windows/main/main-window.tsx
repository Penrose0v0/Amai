/** 主窗口：三个页面对应三层信息——你做了什么、Amai 了解到了什么、Amai 实际看到了什么。 */
import { Activity, lazy, Suspense, useCallback, useMemo, useRef, useState, type ReactNode } from 'react'
import { LoadingState } from '@/components/states'
import { SearchField } from '@/components/toolbar'
import { Segmented } from '@/components/ui/segmented'
import { NodeService, Window } from '@/gen/amai/node/v1/node_pb'
import { t } from '@/lib/i18n'
import { useCommandKey } from '@/lib/list-navigation'
import { useNodeStatus } from '@/lib/node-status'
import { platform } from '@/lib/platform'
import { useSettingsShortcut } from '@/lib/settings-window'
import { useWatch } from '@/lib/streams'
import { cn } from '@/lib/utils'
import { MainWindowContext, PAGES, PageContext, useInspectorWidth, type Destinations, type EraseRequest, type MainPage } from './frame'
import { HubStandstill, standstill } from './hub-standstill'

const CONTENT: Record<MainPage, React.LazyExoticComponent<() => ReactNode>> = {
  activity: lazy(() => import('./activity/activity-page')),
  memories: lazy(() => import('./memories/memories-page')),
  screen: lazy(() => import('./screen/screen-page')),
}
const EraseDialog = lazy(() => import('./erase/erase-dialog'))

function pageTitle(page: MainPage): string {
  switch (page) {
    case 'activity':
      return t('活动')
    case 'memories':
      return t('记忆')
    case 'screen':
      return t('屏幕记录')
  }
}

function searchLabel(page: MainPage): string {
  switch (page) {
    case 'activity':
      return t('搜索活动')
    case 'memories':
      return t('搜索人物与记忆')
    case 'screen':
      return t('搜索屏幕文字')
  }
}

interface Search {
  text: string
  submitted: string
  submission: number
}

const NO_SEARCH: Search = { text: '', submitted: '', submission: 0 }

type Arrival = { value: unknown; sequence: number }

export function MainWindow() {
  const [page, setPage] = useState<MainPage>('memories')
  const [visited, setVisited] = useState<readonly MainPage[]>(['memories'])
  const [search, setSearch] = useState<Partial<Record<MainPage, Search>>>({})
  const [arrivals, setArrivals] = useState<Partial<Record<MainPage, Arrival>>>({})
  const [erase, setErase] = useState<EraseRequest>()
  const [slots, setSlots] = useState<Partial<Record<MainPage, HTMLElement | null>>>({})
  // 每页一个固定的函数：每次渲染都换一个的话，React 会先以 null 再以元素各调用一次，永远停不下来。
  const [slotRefs] = useState(() => {
    const report = (of: MainPage) => (element: HTMLElement | null) => setSlots((current) => ({ ...current, [of]: element }))
    return { activity: report('activity'), memories: report('memories'), screen: report('screen') }
  })
  const [inspectors, setInspectors] = useState<Partial<Record<MainPage, boolean>>>({})
  const [inspectorWidth, setInspectorWidth] = useInspectorWidth()
  const sequence = useRef(0)
  const searchField = useRef<HTMLInputElement>(null)

  const open = useCallback(<Page extends MainPage>(next: Page, destination?: Destinations[Page]) => {
    setPage(next)
    setVisited((pages) => (pages.includes(next) ? pages : [...pages, next]))
    if (!destination) return
    sequence.current += 1
    const arrival = { value: destination, sequence: sequence.current }
    setArrivals((current) => ({ ...current, [next]: arrival }))
    // 跳到一个位置就是在浏览：留着上一次的关键词，要看的那一条可能不在结果里。
    setSearch((current) => ({ ...current, [next]: NO_SEARCH }))
  }, [])
  const reportInspector = useCallback((of: MainPage, isOpen: boolean) => setInspectors((current) => ({ ...current, [of]: isOpen })), [])
  const mainWindow = useMemo(() => ({ page, open, beginErase: setErase }), [page, open])

  // 从菜单、助手回答里的来源打开的位置。
  useWatch(NodeService.method.watchNavigation, { window: Window.MAIN }, ({ destination }) => {
    switch (destination.case) {
      case 'mainDefault':
        return open('memories')
      case 'activityDay':
        return open('activity', { day: destination.value.day })
      case 'memoryCategory':
        return open('memories', { category: destination.value.category })
    }
  })

  useCommandKey('1', () => open('activity'))
  useCommandKey('2', () => open('memories'))
  useCommandKey('3', () => open('screen'))
  useCommandKey('f', () => searchField.current?.select())
  useSettingsShortcut()

  const status = useNodeStatus()
  const blocked = status && standstill(status)
  const current = search[page] ?? NO_SEARCH
  const inspectorOpen = inspectors[page] ?? false
  const drag = platform() === 'macos' ? { 'data-tauri-drag-region': true } : {}
  return (
    <MainWindowContext value={mainWindow}>
      {/* 各页留在下面：好了之后还是原来的样子。 */}
      {blocked ? <HubStandstill issue={blocked} status={status} /> : null}
      <div className="relative h-full" inert={Boolean(blocked)}>
        {/*
          顶栏浮在内容与检查器上面。两侧按同样的比例分掉剩下的宽度，切换页面的控件就在内容区的正中；打开检查器之后右侧多出
          检查器那一段，它跟着内容区移动，搜索框落在检查器上方。放不下时先缩搜索框。
        */}
        <header className="absolute inset-x-0 top-0 z-20 flex h-(--toolbar-height) items-center" {...drag}>
          <div className="min-w-(--titlebar-inset) flex-1" {...drag} />
          <Segmented
            size="toolbar"
            aria-label={t('页面')}
            value={page}
            onValueChange={(next) => open(next)}
            options={PAGES.map((value) => ({
              value,
              label: pageTitle(value),
              title: t('活动：你做了什么。记忆：Amai 了解到了什么。屏幕记录：Amai 实际看到了什么。'),
            }))}
          />
          <div className="flex min-w-min shrink grow items-center" style={{ flexBasis: inspectorOpen ? inspectorWidth : 0 }} {...drag}>
            <div className="flex flex-1 items-center justify-end pr-4 pl-2" {...drag}>
              {visited.map((of) => (
                <div key={of} ref={slotRefs[of]} className={cn('gap-2', of === page ? 'flex' : 'hidden')} />
              ))}
            </div>
            <div className="flex min-w-[208px] shrink justify-end pr-2" style={{ flexBasis: inspectorOpen ? inspectorWidth : 334 }} {...drag}>
              <SearchField
                ref={searchField}
                className="w-full max-w-[326px]"
                label={searchLabel(page)}
                value={current.text}
                // 删到一个字也不剩就是不搜了，不用再按回车。
                onValueChange={(text) => setSearch((all) => ({ ...all, [page]: { ...current, text, submitted: text === '' ? '' : current.submitted } }))}
                onSubmit={(text) => setSearch((all) => ({ ...all, [page]: { text, submitted: text.trim(), submission: current.submission + 1 } }))}
              />
            </div>
          </div>
        </header>
        {visited.map((of) => {
          const Content = CONTENT[of]
          return (
            <Activity key={of} mode={of === page ? 'visible' : 'hidden'}>
              <main className="h-full" aria-label={pageTitle(of)}>
                <PageContext
                  value={{
                    page: of,
                    keywords: search[of]?.submitted ?? '',
                    submission: search[of]?.submission ?? 0,
                    active: of === page,
                    actions: slots[of] ?? null,
                    destination: arrivals[of],
                    inspectorWidth,
                    setInspectorWidth,
                    reportInspector,
                  }}
                >
                  <Suspense fallback={<LoadingState className="pt-32" />}>
                    <Content />
                  </Suspense>
                </PageContext>
              </main>
            </Activity>
          )
        })}
      </div>
      {erase ? (
        <Suspense fallback={null}>
          <EraseDialog request={erase} onClose={() => setErase(undefined)} />
        </Suspense>
      ) : null}
    </MainWindowContext>
  )
}
