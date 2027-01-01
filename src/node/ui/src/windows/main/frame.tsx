/**
 * 主窗口的框架：顶栏（切换页面、当前页的操作、搜索）、内容与检查器的位置、页面之间的跳转、删除时间段。
 *
 * 三个页面各在自己的文件里，只通过这里的几个接口与框架打交道：
 *
 *   export default function ActivityPage() {
 *     const { keywords } = usePage()                        // 已经提交的关键词；空字符串是浏览
 *     useDestination('activity', (to) => setDay(to.day))    // 从别处跳到这一页的某个位置
 *     const { open, beginErase } = useMainWindow()          // 跳到别的页面、删除时间段
 *     return (
 *       <InspectorLayout panel={selected ? <Inspector …/> : null} onCollapse={() => select(undefined)}>
 *         <PageActions><ToolbarButton …/></PageActions>
 *         <PageBar>…</PageBar>
 *         <PageScroll>…</PageScroll>
 *       </InspectorLayout>
 *     )
 *   }
 *
 * 打开过的页面一直留着（隐藏时 effect 会清理，状态与滚动位置保留），切回来时日期、筛选与选中的内容都还在。
 */
import {
  createContext,
  use,
  useCallback,
  useEffect,
  useEffectEvent,
  useLayoutEffect,
  useRef,
  useState,
  type KeyboardEvent,
  type PointerEvent,
  type ReactNode,
  type RefObject,
} from 'react'
import type { Timestamp } from '@bufbuild/protobuf/wkt'
import { createPortal } from 'react-dom'
import { t } from '@/lib/i18n'

export const PAGES = ['activity', 'memories', 'screen'] as const
export type MainPage = (typeof PAGES)[number]

/** 每个页面能跳到的位置。没有给出的项由页面决定（通常是保持当前的样子）。 */
export interface Destinations {
  activity: {
    /** yyyy-MM-dd */
    day?: string
    activityId?: string
  }
  memories: {
    category?: string
    memoryId?: string
    personId?: string
  }
  screen:
    | { /** 从证据跳来：在它的时刻前后选中这一条。 */ observationId: string; at: Date }
    | { from: Date; to: Date }
}

/** 删除时间段的流程从哪里开始。 */
export interface EraseRequest {
  /** 自定义范围的初值。 */
  from: Date
  to: Date
  /** 从一条屏幕记录打开时给出：默认只删它被记录的那一刻。时刻保留契约里的精度，不经过只到毫秒的 `Date`。 */
  record?: {
    time: Timestamp
    /** 同样的内容不止出现一次时：首次到末次。 */
    span?: { from: Timestamp; to: Timestamp; count: number }
  }
}

interface MainWindow {
  page: MainPage
  /** 切换到一个页面，可以同时指定位置。 */
  open: <Page extends MainPage>(page: Page, destination?: Destinations[Page]) => void
  /** 打开删除时间段的流程：先预览会删什么，再单独确认。 */
  beginErase: (range: EraseRequest) => void
}

export interface PageFrame {
  page: MainPage
  /** 顶栏里提交的关键词；空字符串是浏览。 */
  keywords: string
  /** 每提交一次就变：关键词没有改、只是又按了一次回车时，也认得出来。 */
  submission: number
  /** 正在显示。隐藏的页面不处理快捷键。 */
  active: boolean
  /** 这一页的操作在顶栏里的位置。 */
  actions: HTMLElement | null
  destination: { value: unknown; sequence: number } | undefined
  inspectorWidth: number
  setInspectorWidth: (width: number) => void
  reportInspector: (page: MainPage, open: boolean) => void
}

export const MainWindowContext = createContext<MainWindow | null>(null)
export const PageContext = createContext<PageFrame | null>(null)

export function useMainWindow(): MainWindow {
  const value = use(MainWindowContext)
  if (!value) throw new Error('useMainWindow() needs the main window')
  return value
}

function useFrame(): PageFrame {
  const value = use(PageContext)
  if (!value) throw new Error('this component only works inside a page of the main window')
  return value
}

export function usePage(): Pick<PageFrame, 'keywords' | 'submission' | 'active'> {
  return useFrame()
}

/** 有人要跳到这一页的某个位置时调用一次。页面还没有打开过、正被隐藏时，等它显示出来再调用。 */
export function useDestination<Page extends MainPage>(_page: Page, onArrive: (destination: Destinations[Page]) => void): void {
  const { destination } = useFrame()
  const handled = useRef(0)
  const arrive = useEffectEvent((value: unknown) => onArrive(value as Destinations[Page]))
  useEffect(() => {
    // 页面每次重新显示都会再走到这里：同一次跳转只处理一遍，不能把用户之后的操作冲掉。
    if (!destination || destination.sequence === handled.current) return
    handled.current = destination.sequence
    arrive(destination.value)
  }, [destination])
}

/** 当前页面放在顶栏里的操作：一两个 `ToolbarButton`，加"更多"菜单。 */
export function PageActions({ children }: { children: ReactNode }) {
  const { actions } = useFrame()
  return actions ? createPortal(children, actions) : null
}

// 内容与检查器

export const INSPECTOR = { min: 340, ideal: 400, max: 560 }
/** 拖到比这还窄就是要收起来，与系统的分栏相同。 */
const COLLAPSE_BELOW = INSPECTOR.min / 2
/** 页面至少留这么宽：最小的窗口（760）里打开检查器时，检查器先让出宽度。 */
const CONTENT_MIN = 360

export function clampInspectorWidth(width: number): number {
  return Math.round(Math.min(Math.max(width, INSPECTOR.min), INSPECTOR.max))
}

/**
 * 页面在左、检查器在右。`panel` 为空时只有页面。检查器一直铺到窗口顶部，顶栏浮在两者上面。
 * 把分隔线拖到最右边时调用 `onCollapse`：与点关闭按钮一样，取消选择。
 */
export function InspectorLayout({ panel, onCollapse, children }: { panel: ReactNode; onCollapse: () => void; children: ReactNode }) {
  const { page, inspectorWidth, setInspectorWidth, reportInspector } = useFrame()
  const container = useRef<HTMLDivElement>(null)
  const open = Boolean(panel)
  useLayoutEffect(() => {
    reportInspector(page, open)
    return () => reportInspector(page, false)
  }, [page, open, reportInspector])
  return (
    <div ref={container} className="flex h-full">
      <div className="flex min-w-0 flex-1 flex-col pt-(--toolbar-height)">{children}</div>
      {open ? (
        <aside
          aria-label={t('详情')}
          className="relative flex shrink-0 flex-col border-l border-border bg-inspector pt-(--toolbar-height)"
          style={{ width: inspectorWidth, minWidth: INSPECTOR.min, maxWidth: `calc(100% - ${CONTENT_MIN}px)` }}
        >
          <ResizeHandle width={inspectorWidth} onResize={setInspectorWidth} onCollapse={onCollapse} container={container} />
          {panel}
        </aside>
      ) : null}
    </div>
  )
}

interface ResizeHandleProps {
  width: number
  onResize: (width: number) => void
  onCollapse: () => void
  container: RefObject<HTMLDivElement | null>
}

function ResizeHandle({ width, onResize, onCollapse, container }: ResizeHandleProps) {
  const drag = (event: PointerEvent<HTMLDivElement>) => {
    if (!event.currentTarget.hasPointerCapture(event.pointerId) || !container.current) return
    const dragged = container.current.getBoundingClientRect().right - event.clientX
    if (dragged < COLLAPSE_BELOW) onCollapse()
    else onResize(dragged)
  }
  const keyboard = (event: KeyboardEvent) => {
    const step = event.key === 'ArrowLeft' ? 20 : event.key === 'ArrowRight' ? -20 : 0
    if (step === 0) return
    event.preventDefault()
    onResize(width + step)
  }
  return (
    // 可以用键盘调整的分隔条是 ARIA 里的一种控件（window splitter），规则集没有认出它。
    // eslint-disable-next-line jsx-a11y/no-noninteractive-element-interactions
    <div
      role="separator"
      aria-orientation="vertical"
      aria-label={t('调整详情的宽度')}
      aria-valuenow={width}
      aria-valuemin={INSPECTOR.min}
      aria-valuemax={INSPECTOR.max}
      // eslint-disable-next-line jsx-a11y/no-noninteractive-tabindex
      tabIndex={0}
      className="absolute inset-y-0 -left-[3px] z-10 w-[6px] cursor-col-resize focus-visible:bg-ring focus-visible:outline-none"
      onPointerDown={(event) => event.currentTarget.setPointerCapture(event.pointerId)}
      onPointerMove={drag}
      onKeyDown={keyboard}
    />
  )
}

/** 检查器的宽度三页共用，记在这台设备上。 */
export function useInspectorWidth(): [number, (width: number) => void] {
  const [width, setWidth] = useState(() => clampInspectorWidth(Number(localStorage.getItem('amai.inspector-width')) || INSPECTOR.ideal))
  const update = useCallback((next: number) => {
    const value = clampInspectorWidth(next)
    setWidth(value)
    localStorage.setItem('amai.inspector-width', String(value))
  }, [])
  return [width, update]
}
