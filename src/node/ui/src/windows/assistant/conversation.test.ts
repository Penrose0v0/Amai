/** 一段对话从提问到回答的各种走向，对着模拟的 Node 与 Hub。 */
import { beforeEach, describe, expect, test, vi } from 'vitest'
import { AssistantService } from '@/gen/amai/v1/assistant_pb'
import { setBackend } from '@/lib/backend'
import { isHubUnreachable } from '@/lib/errors'
import { call } from '@/lib/rpc'
import { createMockBackend } from '@/mock/backend'
import type { MockWorld } from '@/mock/world'
import { Conversation, isAnswering } from './conversation'

let world: MockWorld
let conversation: Conversation

beforeEach(() => {
  const backend = createMockBackend(new URLSearchParams({ lang: 'zh-Hans' }))
  setBackend(backend)
  world = backend.world
  world.assistant.pace = { searching: 0, thinking: 0, writing: 0 }
  conversation = new Conversation()
})

const state = () => conversation.snapshot()
const last = () => state().turns.at(-1)!
/** 界面上的样子：问题、回答与状态。 */
const shown = () => state().turns.map(({ question, answer, status }) => [question, answer?.text, status])
/** 对话记录里的样子。 */
const recorded = async () => (await call(AssistantService.method.getAssistantTranscript, { sessionId: state().id })).messages.map(({ role, text }) => [role, text])

const settled = () => vi.waitFor(() => expect(isAnswering(state())).toBe(false), { timeout: 3000, interval: 5 })
const showing = (text: string) => vi.waitFor(() => expect(last().answer?.text).toBe(text), { interval: 5 })

async function asked(question: string, options?: Parameters<Conversation['ask']>[1]) {
  conversation.ask(question, options)
  await settled()
}

describe('asking', () => {
  test('shows the answer as it is written and ends with the recorded one', async () => {
    world.assistant.next({ text: '第一段，第二段。', sources: [{ category: 'work', section: 'Lumen' }], holdAt: 4 })
    conversation.ask('  合并是怎么做的？ ')
    expect(last()).toMatchObject({ question: '合并是怎么做的？', status: 'searching', recorded: false })
    await showing('第一段，')
    expect(last().status).toBe('writing')
    expect(state().context?.appName).toBe('Xcode')

    world.assistant.release()
    await settled()
    expect(last()).toMatchObject({ status: 'answered', answer: { text: '第一段，第二段。', sources: [{ category: 'work', section: 'Lumen' }] } })
    expect(last().answer?.record).not.toBe('')
    expect(await recorded()).toEqual([
      ['user', '合并是怎么做的？'],
      ['assistant', '第一段，第二段。'],
    ])
  })

  test('sends what the user chose along with the screen, and asks one question at a time', async () => {
    world.assistant.next({ holdAt: 0 })
    conversation.ask('翻译', { usesMemory: false, attachScreen: true })
    conversation.ask('另一个问题')
    conversation.ask('   ')
    await vi.waitFor(() => expect(last().status).toBe('writing'))
    expect(world.assistant.asked).toMatchObject([{ question: '翻译', includeMemory: false, attachScreen: true, includeLiveContext: true, regenerate: false, sessionId: state().id }])
    expect(state().context?.includesScreenshot).toBe(true)
  })

  test('an empty answer is not a recorded one', async () => {
    world.assistant.next({ text: '' })
    await asked('？')
    expect(last()).toMatchObject({ status: 'answered', answer: { text: '', record: '' } })
    expect(await recorded()).toEqual([['user', '？']])
  })
})

describe('stopping', () => {
  test('keeps what was already written, and the record keeps only the question', async () => {
    world.assistant.next({ text: '写了一半的回答', holdAt: 4 })
    conversation.ask('问题')
    await showing('写了一半')
    conversation.stop()
    expect(shown()).toEqual([['问题', '写了一半', 'stopped']])
    expect(last().answer?.record).toBe('')
    expect(await recorded()).toEqual([['user', '问题']])
  })

  test('before the first word leaves an unanswered question that can be asked again', async () => {
    world.assistant.next({ holdAt: 0 }, { text: '这次有了' })
    conversation.ask('翻译这一段', { usesMemory: false })
    await vi.waitFor(() => expect(last().status).toBe('writing'))
    conversation.stop()
    expect(shown()).toEqual([['翻译这一段', undefined, 'stopped']])

    conversation.retry(true)
    await settled()
    expect(shown()).toEqual([['翻译这一段', '这次有了', 'answered']])
    expect(world.assistant.asked.at(-1)).toMatchObject({ question: '翻译这一段', includeMemory: false, attachScreen: true })
  })

  test('a question sent while the hub is still winding down waits instead of failing', async () => {
    world.assistant.windsDownFor = 250
    world.assistant.next({ holdAt: 0 }, { text: '新的回答' })
    conversation.ask('第一个')
    await vi.waitFor(() => expect(last().status).toBe('writing'))
    conversation.stop()
    await asked('第二个')
    expect(shown()).toEqual([
      ['第一个', undefined, 'stopped'],
      ['第二个', '新的回答', 'answered'],
    ])
    expect(world.assistant.asked.length).toBeGreaterThan(2)
  })
})

describe('failures', () => {
  test('leave the question with the reason, and asking again replaces it', async () => {
    world.assistant.next({ fails: { at: 'start', how: 'unreachable' } }, { text: '好了' })
    await asked('问题')
    expect(shown()).toEqual([['问题', undefined, 'unanswered']])
    expect(isHubUnreachable(last().error)).toBe(true)

    conversation.retry()
    expect(last().error).toBeUndefined()
    await settled()
    expect(shown()).toEqual([['问题', '好了', 'answered']])
  })

  test.each(['model', 'cut off'] as const)('halfway (%s) keep the part that was written', async (how) => {
    world.assistant.next({ text: '前一半后一半', fails: { at: 'middle', how } })
    await asked('问题')
    expect(shown()).toEqual([['问题', '前一半', 'unanswered']])
    expect(last().error).toBeDefined()
    expect(await recorded()).toEqual([['user', '问题']])
  })

  test('are forgotten once another question is asked', async () => {
    world.assistant.next({ fails: { at: 'context', how: 'model' } }, { text: '好' })
    await asked('一')
    await asked('二')
    expect(state().turns.map((turn) => turn.error)).toEqual([undefined, undefined])
  })
})

describe('regenerating', () => {
  beforeEach(async () => {
    world.assistant.next({ text: '第一版' })
    await asked('问题', { usesMemory: false, attachScreen: true })
  })

  test('replaces the last answer, in the record too', async () => {
    world.assistant.next({ text: '第二版' })
    conversation.regenerate()
    expect(last()).toMatchObject({ question: '问题', status: 'searching', answer: undefined })
    await settled()
    expect(shown()).toEqual([['问题', '第二版', 'answered']])
    expect(world.assistant.asked.at(-1)).toMatchObject({ regenerate: true, question: '', includeMemory: false, attachScreen: false })
    expect(await recorded()).toEqual([
      ['user', '问题'],
      ['assistant', '第二版'],
    ])
  })

  test('keeps the old answer when it could not even start', async () => {
    world.assistant.next({ fails: { at: 'start', how: 'unreachable' } })
    const before = last().answer
    conversation.regenerate()
    await settled()
    expect(last()).toMatchObject({ status: 'answered', answer: before })
    expect(isHubUnreachable(last().error)).toBe(true)
  })

  test('stopped before anything was written brings the old answer back', async () => {
    world.assistant.next({ holdAt: -1 })
    conversation.regenerate()
    await vi.waitFor(() => expect(world.assistant.asked).toHaveLength(2))
    conversation.stop()
    expect(shown()).toEqual([['问题', '第一版', 'answered']])
  })

  test('failing after the hub withdrew the old answer leaves an unanswered question', async () => {
    world.assistant.next({ fails: { at: 'context', how: 'model' } })
    conversation.regenerate()
    await settled()
    expect(shown()).toEqual([['问题', undefined, 'unanswered']])
  })

  test('asks the question again when the answer is no longer in the record', async () => {
    await call(AssistantService.method.deleteAssistantMessage, { messageId: last().answer!.record })
    world.assistant.next({ text: '重新问的' })
    conversation.regenerate()
    await settled()
    expect(shown()).toEqual([['问题', '重新问的', 'answered']])
    expect(world.assistant.asked.at(-1)).toMatchObject({ regenerate: false, question: '问题' })
  })
})

describe('the history', () => {
  test('opens a conversation, showing a question that was asked twice only once', async () => {
    await conversation.open('seed-running')
    expect(shown().map(([question, answer, status]) => [question, answer !== undefined, status])).toEqual([
      ['这周跑步怎么样', true, 'answered'],
      ['下周怎么安排比较好', false, 'unanswered'],
    ])
  })

  test('only the conversation opened last is shown', async () => {
    const first = conversation.open('seed-today')
    const second = conversation.open('seed-advisor')
    await Promise.all([first, second])
    expect(state()).toMatchObject({ id: 'seed-advisor', loading: false })
    expect(last().question).toContain('佐藤教授')
  })

  test('opening another conversation stops the answer in progress', async () => {
    world.assistant.next({ text: '还在写的回答', holdAt: 2 })
    conversation.ask('问题')
    await showing('还在')
    await conversation.open('seed-today')
    world.assistant.release()
    await new Promise((resolve) => setTimeout(resolve, 30))
    expect(isAnswering(state())).toBe(false)
    expect(state().turns).toHaveLength(1)
  })

  test('a conversation that could not be read can be opened again, but not continued', async () => {
    world.setReachable(false)
    await conversation.open('seed-today')
    expect(isHubUnreachable(state().loadError)).toBe(true)
    conversation.ask('接着问')
    expect(state().turns).toEqual([])

    world.setReachable(true)
    await conversation.open('seed-today')
    expect(state().loadError).toBeUndefined()
    expect(state().turns).toHaveLength(1)
  })

  test('a reloaded page goes back to the conversation it was showing', async () => {
    await asked('刚才的问题')
    const { id } = state()
    conversation = new Conversation()
    await conversation.restore()
    expect(state().id).toBe(id)
    expect(last().question).toBe('刚才的问题')

    conversation.reset()
    conversation = new Conversation()
    await conversation.restore()
    expect(state().turns).toEqual([])
  })

  test('a conversation deleted elsewhere disappears, an unsent question does not', async () => {
    await asked('问题')
    await conversation.verify()
    expect(state().turns).toHaveLength(1)
    await call(AssistantService.method.deleteAssistantSession, { sessionId: '' })
    await conversation.verify()
    expect(state().turns).toEqual([])

    world.assistant.next({ fails: { at: 'start', how: 'unreachable' } })
    await asked('没有送到的问题')
    world.assistant.conversations.clear()
    await conversation.verify()
    expect(state().turns).toHaveLength(1)
  })
})

describe('deleting', () => {
  test('an answer leaves its question', async () => {
    world.assistant.next({ text: '一' }, { text: '二' })
    await asked('甲')
    await asked('乙')
    await conversation.removeAnswer(state().turns[0]!.key)
    expect(shown()).toEqual([
      ['甲', undefined, 'unanswered'],
      ['乙', '二', 'answered'],
    ])
    expect(await recorded()).toEqual([
      ['user', '甲'],
      ['user', '乙'],
      ['assistant', '二'],
    ])
  })

  test('a question takes its answer and its earlier attempts with it', async () => {
    await conversation.open('seed-running')
    await conversation.removeTurn(state().turns[0]!.key)
    expect(shown()).toEqual([['下周怎么安排比较好', undefined, 'unanswered']])
    expect(await recorded()).toEqual([['user', '下周怎么安排比较好']])
  })

  test('finds the right record when a question never reached the hub', async () => {
    world.assistant.next({ fails: { at: 'start', how: 'unreachable' } }, { text: '二' })
    await asked('没有送到')
    await asked('送到了')
    await conversation.removeTurn(state().turns[0]!.key)
    expect(shown()).toEqual([['送到了', '二', 'answered']])
    expect(await recorded()).toHaveLength(2)
  })

  test('the last question removes the conversation from the history', async () => {
    await asked('唯一的问题')
    const { id } = state()
    await conversation.removeTurn(last().key)
    expect(state().turns).toEqual([])
    expect(state().id).not.toBe(id)
    expect((await call(AssistantService.method.listAssistantSessions, {})).sessions.map((session) => session.id)).not.toContain(id)
  })
})
