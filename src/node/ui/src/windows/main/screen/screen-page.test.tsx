import { Code, ConnectError } from '@connectrpc/connect'
import { fireEvent, screen, waitFor, within } from '@testing-library/react'
import { beforeEach, describe, expect, test, vi } from 'vitest'
import { PrivacyLevel } from '@/gen/amai/v1/common_pb'
import { ObservationService } from '@/gen/amai/v1/observation_pb'
import { ChangeKind } from '@/gen/amai/v1/status_pb'
import { writeObservation } from '@/mock/domain/observations'
import { SEED_APPS } from '@/mock/seed/apps'
import type { MockWorld } from '@/mock/world'
import { renderWithMock } from '@/test/render'
import { NOW } from '@/test/setup'
import { MainWindowContext, PageContext, type Destinations } from '../frame'
import { MainWindow } from '../main-window'
import ScreenPage from './screen-page'

/** jsdom 没有排版：给滚动区域一个大小。高到全部记录都画得出来，虚拟列表的测试另外改小。 */
function viewport(width: number, height: number) {
  vi.spyOn(Element.prototype, 'clientWidth', 'get').mockReturnValue(width)
  vi.spyOn(Element.prototype, 'clientHeight', 'get').mockReturnValue(height)
}

beforeEach(() => viewport(1100, 20_000))

async function openScreen(params: Record<string, string> = {}) {
  const view = await renderWithMock(<MainWindow />, params)
  await view.user.click(screen.getByRole('radio', { name: '屏幕记录' }))
  const page = await screen.findByRole('main', { name: '屏幕记录' })
  await within(page).findByRole('radiogroup', { name: '时间范围' })
  const search = async (text: string) => {
    const field = screen.getByRole('searchbox', { name: '搜索屏幕文字' })
    await view.user.clear(field)
    await view.user.type(field, `${text}{Enter}`)
  }
  return { ...view, page: within(page), search }
}

const record = (id: string) => document.querySelector<HTMLElement>(`[data-record="${id}"]`)
const recordIds = () => [...document.querySelectorAll<HTMLElement>('[data-record]')].map((element) => element.dataset.record!)
const findRecord = async (id: string) => {
  await waitFor(() => expect(record(id)).toBeInTheDocument())
  return record(id)!
}
const inspector = () => within(screen.getByRole('complementary', { name: '详情' }))
/** 详情里某一行文字旁边的等级。 */
const levelBeside = (text: string) => inspector().getByText(text).parentElement!.querySelector('button')!

/** 某一个调用出错，而 Hub 仍然连着。 */
const FAILURE = new ConnectError('', Code.Internal)

/** 别的设备补传、或刚刚采集到的一条。 */
function observe(world: MockWorld, id: string, time: Date, text: string) {
  const level = PrivacyLevel.L0
  writeObservation(
    world.store,
    {
      id,
      time: time.getTime(),
      scope: 'window',
      trigger: 'timer',
      idleSeconds: 0,
      keyIdleSeconds: 0,
      image: 'stored',
      redactionCount: 0,
      truncated: false,
      context: { app: SEED_APPS.notes, title: id, appLevel: level, appBasis: 'auto:none', titleLevel: level, titleBasis: 'auto:none' },
      lines: [{ text, level, basis: 'auto:none' }],
      axLines: [],
      axFocus: undefined,
    },
    0,
  )
}

describe('what is shown', () => {
  test('today opens newest first, grouped by hour, and a repeated screen is one record', async () => {
    const { page, world } = await openScreen()
    await findRecord('preview-repeat-4')
    expect(record('preview-repeat-1')).toBeNull()
    expect(record('preview-repeat-4')).toHaveTextContent('4 次')

    const times = recordIds().map((id) => world.store.observations.get(id)!.time)
    expect(times).toEqual([...times].sort((a, b) => b - a))
    expect(Math.min(...times)).toBeGreaterThanOrEqual(new Date('2026-12-04T00:00:00+09:00').getTime())
    const hours = page.getAllByRole('heading', { level: 2 }).map((heading) => heading.textContent)
    expect(hours[0]).toBe('17:00')
    expect(hours.at(-1)).toBe('09:00')
    expect(page.getByText(`已显示全部 ${times.length} 条结果`)).toBeInTheDocument()
  })

  test('several days are grouped by date', async () => {
    const { page, user } = await openScreen()
    await user.click(page.getByRole('radio', { name: '最近 7 天' }))
    await waitFor(() => expect(page.getAllByRole('heading', { level: 2 }).map((heading) => heading.textContent)).toEqual(['今天 · 12月4日', '昨天 · 12月3日', '12月2日 星期三', '12月1日 星期二']))
  })

  test('a search is submitted from the toolbar, marks its hits, and gives way to the timeline when cleared', async () => {
    const { page, search, user } = await openScreen()
    await findRecord('preview-exporter')
    await search('  crdt   幂等 ')
    await waitFor(() => expect(recordIds()).toEqual(['preview-repeat-4']))
    expect(page.queryByRole('heading', { level: 2 })).toBeNull()
    const marks = [...record('preview-repeat-4')!.querySelectorAll('mark')].map((mark) => mark.textContent)
    expect(new Set(marks)).toEqual(new Set(['CRDT', '幂等']))

    await user.keyboard('{Escape}')
    await findRecord('preview-exporter')
  })

  test('pressing return again looks again', async () => {
    const { page, world, search, user } = await openScreen()
    await search('刚写下的一句')
    await page.findByText('没有找到符合条件的屏幕记录')
    observe(world, 'later', new Date(NOW.getTime() - 1000), '刚写下的一句')
    await user.keyboard('{Enter}')
    await findRecord('later')
  })

  test('the app filter offers the apps that were seen, and stays when the range changes', async () => {
    const { page, world, user } = await openScreen()
    await findRecord('preview-exporter')
    await user.click(page.getByRole('button', { name: '全部应用' }))
    expect(screen.queryByRole('menuitemradio', { name: 'Orbit Chat' })).toBeNull()
    await user.click(screen.getByRole('menuitemradio', { name: 'Safari' }))
    const apps = () => new Set(recordIds().map((id) => world.store.observations.get(id)!.context.app.name))
    await waitFor(() => expect(apps()).toEqual(new Set(['Safari'])))

    await user.click(page.getByRole('radio', { name: '昨天' }))
    await waitFor(() => expect(record('preview-repeat-4')).toBeNull())
    expect(apps()).toEqual(new Set(['Safari']))
    expect(page.getByRole('button', { name: 'Safari' })).toBeInTheDocument()
  })

  test('a custom range is searched as soon as one end changes', async () => {
    const { page, user } = await openScreen()
    await user.click(page.getByRole('radio', { name: '自定义' }))
    fireEvent.change(page.getByLabelText('从'), { target: { value: '2026-12-03T16:30:00' } })
    fireEvent.change(page.getByLabelText('到'), { target: { value: '2026-12-03T16:40:00' } })
    await waitFor(() => expect(recordIds()).toEqual(['preview-advisor-mail']))
  })
})

describe('nothing to show', () => {
  test('nothing recorded and nothing found are told apart, and a miss offers a wider range', async () => {
    const { page, search, user } = await openScreen({ scale: 'empty' })
    expect(await page.findByText('这段时间没有屏幕记录')).toBeInTheDocument()

    await search('不存在的内容')
    expect(await page.findByText('没有找到符合条件的屏幕记录')).toBeInTheDocument()
    await user.click(page.getByRole('button', { name: '在最近 7 天里查找' }))
    expect(page.getByRole('radio', { name: '最近 7 天' })).toBeChecked()
    expect(page.queryByRole('button', { name: '在最近 7 天里查找' })).toBeNull()
  })

  test('the first record shows up by itself; later ones do not move the list', async () => {
    const { page, world } = await openScreen({ scale: 'empty' })
    await page.findByText('这段时间没有屏幕记录')
    const capture = (id: string, secondsAgo: number) => {
      observe(world, id, new Date(NOW.getTime() - secondsAgo * 1000), id)
      world.store.changed([ChangeKind.OBSERVATION, id])
    }
    capture('first', 5)
    await findRecord('first')
    capture('second', 1)
    // 变更攒 250 ms 才一起处理。
    await new Promise((resolve) => setTimeout(resolve, 400))
    expect(recordIds()).toEqual(['first'])
  })

  test('a failure is not an empty result: it replaces the old records, closes the record and can be retried', async () => {
    const { page, user, world } = await openScreen()
    await user.click(await findRecord('preview-exporter'))
    world.fail(ObservationService.method.searchObservations, FAILURE)
    await user.click(screen.getByRole('button', { name: '刷新' }))
    expect(await page.findByRole('alert')).toHaveTextContent('无法读取屏幕记录')
    expect(recordIds()).toEqual([])
    expect(screen.queryByRole('complementary', { name: '详情' })).toBeNull()

    world.recover(ObservationService.method.searchObservations)
    await user.click(page.getByRole('button', { name: '重试' }))
    await findRecord('preview-exporter')
  })

  test('comes back by itself when the Hub does', async () => {
    const { page, world } = await openScreen({ offline: '1' })
    expect(await page.findByRole('alert', undefined, { timeout: 3000 })).toHaveTextContent('暂时连不上 Amai Hub')
    world.setReachable(true)
    await findRecord('preview-exporter')
    expect(page.queryByRole('alert')).toBeNull()
  })
})

describe('long lists', () => {
  const scroller = () => record(recordIds()[0]!)!.closest<HTMLElement>('.overflow-y-auto')!
  const scrollTo = (top: number) => {
    scroller().scrollTop = top
    fireEvent.scroll(scroller())
  }
  /** 整个列表的高度，按已经读到的记录排版。 */
  const listHeight = () => Number.parseFloat(record(recordIds()[0]!)!.parentElement!.style.height)

  async function openWeek() {
    const view = await openScreen({ scale: 'large' })
    await view.user.click(view.page.getByRole('radio', { name: '最近 7 天' }))
    await waitFor(() => expect(view.page.getAllByRole('heading', { level: 2 })[0]).toHaveTextContent('今天'))
    return view
  }

  test('reading on neither repeats nor skips records, though new ones keep arriving', async () => {
    const { page, world } = await openWeek()
    const stored = new Set(world.store.observations.keys())
    const seen: string[] = []
    const end = () => page.queryByText(/已显示全部/)
    for (let height = 0; !end(); ) {
      observe(world, `new-${height}`, new Date(NOW.getTime() + 1000), `刚刚出现的内容 ${height}`)
      scrollTo(height)
      height = listHeight()
      await waitFor(() => expect(listHeight() > height || end()).toBeTruthy())
      seen.push(...recordIds().filter((id) => !seen.includes(id)))
    }
    expect(seen.length).toBeGreaterThan(1000)
    expect(end()!.textContent.replace(/\D/g, '')).toBe(String(seen.length))
    expect(seen.every((id) => stored.has(id))).toBe(true)
  })

  test('only the rows around the viewport are in the page, wherever it is scrolled', async () => {
    viewport(1100, 720)
    await openWeek()
    // 滚到底、读下一页，来回几次；四列、每行不到两百像素，上下各多画几行。
    for (let step = 0; step < 6; step += 1) {
      const height = listHeight()
      scrollTo(height - 720)
      await waitFor(() => expect(listHeight()).toBeGreaterThan(height))
      expect(recordIds().length).toBeLessThanOrEqual(48)
    }
    scrollTo(0)
    expect(recordIds().length).toBeLessThanOrEqual(48)
  })

  test('pictures that fly past are not fetched; those where the list comes to rest are', async () => {
    viewport(1100, 720)
    await openWeek()
    const height = listHeight()
    scrollTo(height - 720)
    await waitFor(() => expect(listHeight()).toBeGreaterThan(height))
    const before = recordIds()
    scrollTo(listHeight() - 720)
    const arrived = () => recordIds().filter((id) => !before.includes(id)).map((id) => record(id)!.querySelector('img[decoding]')).filter((image) => image !== null)
    expect(arrived()).not.toEqual([])
    expect(arrived().some((image) => image.hasAttribute('src'))).toBe(false)
    await waitFor(() => expect(arrived().every((image) => image.hasAttribute('src'))).toBe(true))
  })

  test('a page that cannot be read leaves the others, and is read again on request', async () => {
    viewport(1100, 720)
    const { page, user, world } = await openWeek()
    world.fail(ObservationService.method.searchObservations, FAILURE)
    const height = listHeight()
    scrollTo(height - 720)
    expect(await page.findByRole('alert')).toHaveTextContent('后面的结果没有读出来')
    expect(listHeight()).toBe(height)
    expect(recordIds()).not.toEqual([])

    world.recover(ObservationService.method.searchObservations)
    await user.click(page.getByRole('button', { name: '重试' }))
    await waitFor(() => expect(listHeight()).toBeGreaterThan(height))
    expect(page.queryByRole('alert')).toBeNull()
  })
})

describe('one record', () => {
  test('opens with its text in reading order, where it came from, and closes with escape', async () => {
    const { user, world } = await openScreen()
    await user.click(await findRecord('preview-repeat-4'))
    await inspector().findByText('屏幕文字（8 块）')
    const lines = inspector().getAllByRole('listitem').map((item) => item.querySelector('p')!.textContent)
    expect(lines).toEqual(world.store.observations.get('preview-repeat-4')!.blocks.map((block) => block.text))
    expect(inspector().getByText(/之间出现了 4 次，这里显示的是最近的一次/)).toBeInTheDocument()

    await user.click(inspector().getByRole('button', { name: '技术细节' }))
    expect(inspector().getByText('preview-repeat-4')).toBeInTheDocument()

    await user.keyboard('{Escape}')
    expect(screen.queryByRole('complementary', { name: '详情' })).toBeNull()
    await waitFor(() => expect(record('preview-repeat-4')).toHaveFocus())
  })

  test('the arrow keys walk through the records, and the focus follows', async () => {
    const { user } = await openScreen()
    const [first, second] = await waitFor(() => {
      expect(recordIds().length).toBeGreaterThan(1)
      return recordIds()
    })
    await user.keyboard('{ArrowRight}')
    expect(record(first!)).toHaveAttribute('aria-pressed', 'true')
    await user.keyboard('{ArrowRight}')
    await waitFor(() => expect(record(second!)).toHaveFocus())
    expect(record(first!)).toHaveAttribute('aria-pressed', 'false')
    // 空格打开的是正有焦点的这一条：它已经选中，再按一次就关上。
    await user.keyboard(' ')
    expect(record(second!)).toHaveAttribute('aria-pressed', 'false')
  })

  test('changing one block changes it wherever that text appears in the same window, and nowhere else', async () => {
    const { user, world } = await openScreen()
    await user.click(await findRecord('preview-exporter'))
    const line = 'struct NoteExporter {'
    await inspector().findByText(line)
    expect(levelBeside(line)).toHaveTextContent('L1 中')
    await user.click(levelBeside(line))
    await user.click(screen.getByRole('menuitemradio', { name: 'L4 受保护' }))
    await waitFor(() => expect(levelBeside(line)).toHaveTextContent('L4 受保护'))
    expect(inspector().getByText('用户设定')).toBeInTheDocument()
    expect(levelBeside('import Foundation')).toHaveTextContent('L1 中')

    // 同一个窗口稍后的那一屏有同一行；另一个窗口里相同的一行不受影响。
    const blocks = [...world.store.observations.values()].flatMap((row) => row.blocks.filter((block) => block.text === line).map((block) => [row.id, block.level] as const))
    expect(blocks.length).toBeGreaterThan(1)
    expect(new Set(blocks.map(([, level]) => level))).toEqual(new Set([PrivacyLevel.L4]))
    const imports = [...world.store.observations.values()].flatMap((row) => row.blocks.filter((block) => block.text === 'import Foundation'))
    expect(imports.some((block) => block.level === PrivacyLevel.L4)).toBe(false)
  })

  test('the whole record, its app and its window title are set apart from each other', async () => {
    const { user } = await openScreen()
    await user.click(await findRecord('preview-exporter'))
    await user.click(await inspector().findByRole('button', { name: '整条设为' }))
    await user.click(screen.getByRole('menuitemradio', { name: 'L2 高' }))
    await waitFor(() => expect(inspector().getAllByRole('button', { name: /: L2 高$/ })).toHaveLength(7 + 2))

    await user.click(inspector().getByRole('button', { name: '应用: L2 高' }))
    await user.click(screen.getByRole('menuitemradio', { name: 'L0 低' }))
    expect(await inspector().findByRole('button', { name: '应用: L0 低' })).toBeInTheDocument()
    expect(inspector().getByRole('button', { name: '窗口标题: L2 高' })).toBeInTheDocument()
  })

  test('a level that could not be saved is reported, and stays what it was', async () => {
    const { user, world } = await openScreen()
    await user.click(await findRecord('preview-exporter'))
    await inspector().findByRole('button', { name: '窗口标题: L1 中' })
    world.fail(ObservationService.method.setContextPrivacy, FAILURE)
    await user.click(inspector().getByRole('button', { name: '窗口标题: L1 中' }))
    await user.click(screen.getByRole('menuitemradio', { name: 'L3 极高' }))
    expect(await inspector().findByRole('alert')).toHaveTextContent('等级没有修改：出错了，请重试。')
    await waitFor(() => expect(inspector().getByRole('button', { name: '窗口标题: L1 中' })).toBeEnabled())
  })

  test('a record that is gone is told apart from one that cannot be read', async () => {
    const { user, world } = await openScreen()
    world.fail(ObservationService.method.getObservation, FAILURE)
    await user.click(await findRecord('preview-exporter'))
    expect(await inspector().findByRole('alert')).toHaveTextContent('无法读取这条屏幕记录')
    world.recover(ObservationService.method.getObservation)
    world.store.observations.delete('preview-exporter')
    await user.click(inspector().getByRole('button', { name: '重试' }))
    expect(await inspector().findByText('这条屏幕记录已不存在')).toBeInTheDocument()
  })
})

describe('coming back to the page', () => {
  const leaveAndReturn = async ({ user }: Awaited<ReturnType<typeof openScreen>>) => {
    await user.click(screen.getByRole('radio', { name: '记忆' }))
    await user.click(screen.getByRole('radio', { name: '屏幕记录' }))
    // 要不要重新检索在显示出来之后才决定。
    await new Promise((resolve) => setTimeout(resolve, 20))
  }

  test('reads again after a minute, not before', async () => {
    const view = await openScreen()
    await findRecord('preview-exporter')
    observe(view.world, 'later', new Date(NOW.getTime() + 5000), '后来的内容')
    vi.setSystemTime(NOW.getTime() + 50_000)
    await leaveAndReturn(view)
    expect(record('later')).toBeNull()
    vi.setSystemTime(NOW.getTime() + 61_000)
    await leaveAndReturn(view)
    await findRecord('later')
  })

  test('leaves the list alone while a record is open', async () => {
    const view = await openScreen()
    await view.user.click(await findRecord('preview-exporter'))
    observe(view.world, 'later', new Date(NOW.getTime() + 5000), '后来的内容')
    vi.setSystemTime(NOW.getTime() + 600_000)
    await leaveAndReturn(view)
    expect(record('later')).toBeNull()
    expect(record('preview-exporter')).toHaveAttribute('aria-pressed', 'true')
  })
})

describe('arriving from another page', () => {
  /** 主窗口里跳转到这一页时给它的那几样。 */
  function Arrived({ at }: { at: Destinations['screen'] }) {
    const frame = { page: 'screen', keywords: '', submission: 0, active: true, actions: null, inspectorWidth: 400, setInspectorWidth: () => {}, reportInspector: () => {} } as const
    return (
      <MainWindowContext value={{ page: 'screen', open: () => {}, beginErase: () => {} }}>
        <PageContext value={{ ...frame, destination: { value: at, sequence: 1 } }}>
          <ScreenPage />
        </PageContext>
      </MainWindowContext>
    )
  }

  test('evidence opens the very record it points at, though the list only shows its last repeat', async () => {
    // 预先算出时刻：第一次出现，列表里合并进了后面那一次。
    const first = await renderWithMock(<p />)
    const at = new Date(first.world.store.observations.get('preview-repeat-1')!.time)
    first.unmount()

    const { user } = await renderWithMock(<Arrived at={{ observationId: 'preview-repeat-1', at }} />)
    await user.click(await inspector().findByRole('button', { name: '技术细节' }))
    expect(inspector().getByText('preview-repeat-1')).toBeInTheDocument()
    await waitFor(() => expect(recordIds()).toEqual(['preview-repeat-2']))
    expect(screen.getByRole('radio', { name: '自定义' })).toBeChecked()

    // 换一条之后就是普通的选择。
    await user.click(record('preview-repeat-2')!)
    await waitFor(() => expect(inspector().queryByText('preview-repeat-1')).toBeNull())
  })

  test('a range shows what was recorded in it', async () => {
    const [from, to] = ['2026-12-03T16:30:00+09:00', '2026-12-03T16:40:00+09:00'].map((text) => new Date(text)) as [Date, Date]
    await renderWithMock(<Arrived at={{ from, to }} />)
    await waitFor(() => expect(recordIds()).toEqual(['preview-advisor-mail']))
  })
})
