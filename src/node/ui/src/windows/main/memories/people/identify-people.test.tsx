/** "识别人物"是一次要跑很久的模型调用：它不能因为用户去看别的内容而中断，回来时状态与结果都要还在。 */
import { Code, ConnectError, type HandlerContext } from '@connectrpc/connect'
import { screen, waitFor, within } from '@testing-library/react'
import { describe, expect, test } from 'vitest'
import { IdentifyPeopleResult, PeopleService } from '@/gen/amai/v1/people_pb'
import { HUB_UNREACHABLE } from '@/lib/errors'
import { call } from '@/lib/rpc'
import type { MockWorld } from '@/mock/world'
import { failing } from '@/test/failures'
import { cardOf, expectNoDialog, openSocial, settled, shownMemories, type SocialPage } from './test-people'

const RUNNING = '正在从已有的记忆里识别人物…'

/** 停在进行中的一次识别，由测试决定怎样结束。 */
function held(world: MockWorld) {
  const { promise, resolve } = Promise.withResolvers<IdentifyPeopleResult>()
  const contexts: HandlerContext[] = []
  world.identifyPeople = (context) => {
    contexts.push(context)
    return promise
  }
  return { contexts, finish: resolve }
}

/** 像记忆生成那样，把这些记忆关联到一个人。 */
async function link(world: MockWorld, memoryIds: readonly string[]) {
  const [person] = world.store.people.values()
  for (const memoryId of memoryIds) await call(PeopleService.method.linkPersonMemory, { personId: person!.id, memoryId })
}

async function start({ page, user }: SocialPage, button = '识别人物…') {
  await user.click(await page.findByRole('button', { name: button }))
  const dialog = within(await screen.findByRole('alertdialog', { name: '从已有的记忆里识别人物？' }))
  await user.click(dialog.getByRole('button', { name: '开始识别' }))
}

const visit = async ({ user }: SocialPage, name: string) => user.click(screen.getByRole('radio', { name }))

test('asks first and says that the text may go to a cloud model; cancelling starts nothing', async () => {
  const { page, user, world } = await openSocial()
  const { contexts } = held(world)
  await user.click(await page.findByRole('button', { name: '识别人物…' }))
  const dialog = within(await screen.findByRole('alertdialog', { name: '从已有的记忆里识别人物？' }))
  expect(dialog.getByText(/云端模型，这时记忆的文字会发送给它/)).toBeInTheDocument()
  await user.click(dialog.getByRole('button', { name: '取消' }))
  expectNoDialog()
  expect(contexts).toEqual([])
  expect(page.getByText(/有 4 条社交记忆还没有关联到人物/)).toBeInTheDocument()
})

test('has an hour to finish, and says how many memories were linked', async () => {
  const view = await openSocial()
  const { page, world } = view
  const { contexts, finish } = held(world)
  await start(view)
  expect(await page.findByText(RUNNING)).toBeInTheDocument()
  expect(page.queryByRole('button', { name: '识别人物…' })).toBeNull()
  expect(contexts).toHaveLength(1)
  expect(contexts[0]!.timeoutMs()).toBeGreaterThan(3_500_000)

  await link(world, shownMemories().slice(0, 3))
  finish(IdentifyPeopleResult.COMPLETED)
  expect(await page.findByText('已经为 3 条社交记忆关联了人物。')).toBeInTheDocument()
  expect(page.queryByText(RUNNING)).toBeNull()
  // 剩下的一条还可以再识别一次。
  await settled(() => expect(page.getByText(/有 1 条社交记忆还没有关联到人物/)).toBeInTheDocument())
})

describe('while the user is elsewhere', () => {
  test('it goes on, and is still shown on return', async () => {
    const view = await openSocial()
    const { page, world } = view
    const { contexts, finish } = held(world)
    await start(view)
    await page.findByText(RUNNING)

    await visit(view, '工作')
    expect(page.queryByText(RUNNING)).toBeNull()
    await visit(view, '社交')
    expect(await page.findByText(RUNNING)).toBeInTheDocument()

    await visit(view, '屏幕记录')
    await screen.findByRole('main', { name: '屏幕记录' })
    await visit(view, '记忆')
    expect(page.getByText(RUNNING)).toBeInTheDocument()
    expect(contexts).toHaveLength(1)
    expect(contexts[0]!.signal.aborted).toBe(false)

    finish(IdentifyPeopleResult.COMPLETED)
    expect(await page.findByText('识别完成，没有找到可以关联的人物。')).toBeInTheDocument()
  })

  test('a result that arrived in the meantime waits to be seen, and is gone after that', async () => {
    const view = await openSocial()
    const { page, world, client } = view
    const { finish } = held(world)
    await start(view)
    await page.findByText(RUNNING)
    const all = shownMemories()
    await visit(view, '工作')
    await link(world, all)
    finish(IdentifyPeopleResult.COMPLETED)
    await waitFor(() => expect(client.isMutating()).toBe(0))

    await visit(view, '社交')
    expect(await page.findByText('已经为 4 条社交记忆关联了人物。')).toBeInTheDocument()
    // 都关联上了：没有可以再识别的，但结果还在。
    await settled(() => expect(shownMemories()).toEqual([]))
    expect(page.getByText('已经为 4 条社交记忆关联了人物。')).toBeInTheDocument()
    expect(page.queryByRole('button', { name: '识别人物…' })).toBeNull()

    await visit(view, '工作')
    await visit(view, '社交')
    await page.findByText('7 位')
    expect(page.queryByText(/已经为/)).toBeNull()
    expect(page.queryByRole('heading', { name: '尚未关联人物' })).toBeNull()
  })
})

describe('when it does not finish', () => {
  test.each([
    [IdentifyPeopleResult.INCOMPLETE, '这次识别没有做完，已经关联的部分保留着。可以再运行一次继续。'],
    [IdentifyPeopleResult.BUSY, 'Amai 正在整理记忆，稍后再试。'],
    [IdentifyPeopleResult.MODEL_UNAVAILABLE, '记忆生成的模型现在不可用。请在设置里检查模型。'],
    [IdentifyPeopleResult.GENERATION_DISABLED, '记忆生成没有开启。在设置里开启之后才能识别人物。'],
    [IdentifyPeopleResult.UNSPECIFIED, '识别人物没有成功。'],
  ])('the reason is given (result %i)', async (result, reason) => {
    const view = await openSocial()
    view.world.identifyPeople = () => Promise.resolve(result)
    await start(view)
    expect(await view.page.findByText(`识别没有完成：${reason}`)).toBeInTheDocument()
    // 没有关联的记忆都还列着。
    expect(cardOf(view.page.getByRole('heading', { name: '尚未关联人物' })).getByText('4 条记忆')).toBeInTheDocument()
  })

  test.each([
    [new ConnectError(HUB_UNREACHABLE, Code.Unavailable), '连不上 Amai Hub。'],
    [new ConnectError('the model said: 你好', Code.Internal), '识别人物没有成功。'],
  ])('a failed call is explained without the message of the backend (%s)', async (error, reason) => {
    const view = await openSocial()
    view.world.identifyPeople = () => Promise.reject(error)
    await start(view)
    expect(await view.page.findByText(`识别没有完成：${reason}`)).toBeInTheDocument()
  })

  test('it can be tried again, which asks again', async () => {
    const view = await openSocial()
    const { page, world } = view
    world.identifyPeople = () => Promise.resolve(IdentifyPeopleResult.BUSY)
    await start(view)
    await page.findByText(/^识别没有完成/)
    world.identifyPeople = () => Promise.resolve(IdentifyPeopleResult.COMPLETED)
    await start(view, '重试…')
    expect(await page.findByText('识别完成，没有找到可以关联的人物。')).toBeInTheDocument()
    expect(page.queryByText(/^识别没有完成/)).toBeNull()
  })
})

test('a finished run is not called a failure because the links could not be counted', async () => {
  const view = await openSocial()
  const { finish } = held(view.world)
  await start(view)
  await view.page.findByText(RUNNING)
  failing(PeopleService.method.listPersonLinks)
  finish(IdentifyPeopleResult.COMPLETED)
  expect(await view.page.findByText('识别完成。')).toBeInTheDocument()
})
