/**
 * 把合成内容写进模拟的 Hub：先是屏幕记录，再是由它们得出的活动、记忆与人物，最后删掉一个时刻，留下"来源已删除"的例子。
 *
 * **全部内容都是编出来的**，与 macOS 版的隔离预览（PreviewSeed.swift）是同一套。
 */
import { PrivacyLevel } from '@/gen/amai/v1/common_pb'
import { EvidenceRole } from '@/gen/amai/v1/records_pb'
import type { Locale } from '@/lib/i18n'
import { confirmMemory, createMemory, mergeMemories, retireMemory, updateMemory } from '../domain/memories'
import { erase, writeObservation } from '../domain/observations'
import { saveActivity } from '../domain/activities'
import type { DerivedLevel, Store, Target } from '../store'
import { seedActivities } from './activities'
import { SEED_APPS } from './apps'
import { seedBulk } from './bulk'
import { SeedClock } from './clock'
import { seedMemories, type SeedEvidence } from './memories'
import { seedNotes } from './notes'
import { seedPeople } from './people'
import { seedShots } from './plan'
import { resolveText, type SeedLevel, type Text, type Tri } from './text'

const MODEL = 'auto:llm:preview-model'

export type Scale = 'normal' | 'empty' | 'large'

export interface SeedOptions {
  locale: Locale
  scale: Scale
  now: Date
}

/** 内容按名字互相引用：名字对应的标识在写入之后才有。 */
export interface SeedContext {
  store: Store
  clock: SeedClock
  text: (text: Text) => string
  activity: (key: string) => string
  memory: (key: string) => string
  target: (evidence: SeedEvidence) => Target
  /** 某个时刻的那次 Agent 运行。 */
  run: (age: number) => string
}

export function levelOf(level: SeedLevel): PrivacyLevel {
  return level === null ? PrivacyLevel.UNSPECIFIED : level + 1
}

export const inherited = (floor: SeedLevel): DerivedLevel => ({ level: PrivacyLevel.UNSPECIFIED, basis: 'inherited', floor: levelOf(floor) })
export const fixed = (level: SeedLevel, basis: string): DerivedLevel => ({ level: levelOf(level), basis, floor: PrivacyLevel.UNSPECIFIED })

export function seedStore(store: Store, { locale, scale, now }: SeedOptions): void {
  if (scale === 'empty') return
  const clock = new SeedClock(now)
  const text = (value: Text) => resolveText(value, locale)
  const run = (age: number) => `agent:run-preview-${clock.dayString(clock.ago(age)).replaceAll('-', '')}`
  const activityIds = new Map<string, string>()
  const memoryIds = new Map<string, string>()
  const idOf = (ids: Map<string, string>) => (key: string) => {
    const id = ids.get(key)
    if (id === undefined) throw new Error(`unknown seed key ${key}`)
    return id
  }
  const target = (evidence: SeedEvidence): Target => {
    if (evidence.kind === 'activity') return { kind: 'activity', id: idOf(activityIds)(evidence.key) }
    if (evidence.kind === 'observation') return evidence
    const block = store.observations.get(evidence.observation)?.blocks[evidence.index]
    if (!block) throw new Error(`no block ${evidence.index} in ${evidence.observation}`)
    return { kind: 'block', id: block.id }
  }
  const context: SeedContext = { store, clock, text, activity: idOf(activityIds), memory: idOf(memoryIds), target, run }

  const shots = seedShots(clock, scale === 'large')
  const triggers = ['timer', 'typingPause', 'windowFocus', 'scrollStop', 'click', 'visualChange']
  shots.forEach((shot, index) => {
    const { scene, ax, ...rest } = shot
    writeObservation(
      store,
      {
        ...rest,
        context: {
          app: SEED_APPS[scene.app],
          title: scene.title === null ? undefined : text(scene.title),
          appLevel: levelOf(scene.appLevel),
          appBasis: scene.appLevel === null ? 'auto:none' : MODEL,
          titleLevel: levelOf(scene.titleLevel),
          titleBasis: scene.titleLevel === null ? 'auto:none' : MODEL,
        },
        lines: scene.lines.map((line) => ({ text: text(line.text), level: levelOf(line.level), basis: line.basis ?? (line.level === null ? 'auto:none' : MODEL) })),
        axLines: (ax?.blocks ?? []).map(({ text: value, role, level, box: [x, y, width, height] }) => ({ text: text(value), level: levelOf(level), basis: MODEL, role, box: { x, y, width, height } })),
        axFocus: ax?.focus,
        trigger: shot.scope === 'app' ? 'appSwitch' : triggers[index % triggers.length]!,
        idleSeconds: (index % 7) * 1.5,
        keyIdleSeconds: (index % 5) * 2.5,
      },
      index,
    )
  })

  for (const activity of seedActivities(clock)) {
    const origin = activity.origin === 'agent' ? run((clock.now - activity.start) / 86_400_000) : activity.origin
    const row = saveActivity(
      store,
      {
        id: undefined,
        day: clock.dayString(activity.start),
        start: activity.start,
        end: activity.end,
        title: text(activity.title),
        summary: text(activity.summary),
        category: activity.category,
        apps: activity.apps.map((app) => SEED_APPS[app].bundle),
        confidence: activity.confidence,
        privacy: inherited(activity.level),
      },
      origin,
      Math.min(activity.end + 12 * 60_000, clock.now),
    )
    activityIds.set(activity.key, row.id)
    if (activity.origin === 'rule:idle' || activity.origin === 'rule:privacy') continue
    // 来源是时间范围内有内容的屏幕记录（同时进行的几件事按应用分开）：前三条是关键证据，其余只算覆盖范围；模型写的活动再引用其中
    // 两个内容块。
    const isAgent = activity.origin === 'agent'
    const inside = shots.filter((shot) => shot.time >= activity.start && shot.time <= activity.end && shot.scope !== 'app' && activity.apps.includes(shot.scene.app))
    const links: { target: Target; role: EvidenceRole }[] = inside.map((shot, index) => ({
      target: { kind: 'observation', id: shot.id },
      role: index < 3 || !isAgent ? EvidenceRole.KEY : EvidenceRole.COVERAGE,
    }))
    const first = inside[0] && store.observations.get(inside[0].id)
    if (isAgent && first) {
      for (const block of first.blocks.slice(0, 2)) links.push({ target: { kind: 'block', id: block.id }, role: EvidenceRole.KEY })
    }
    store.addLinks({ kind: 'activity', id: row.id }, links, origin, row.createdAt)
  }
  // 用户事后改过的一条：标题与摘要换成自己的说法，从此不再被自动改写。
  const mail = store.activities.get(context.activity('y-mail'))!
  saveActivity(
    store,
    {
      ...mail,
      title: text(['回复佐藤教授关于论文初稿的意见', "Replying to Prof. Sato's comments on the draft", '論文ドラフトへの佐藤先生のコメントに返信']),
      summary: text([
        '老师建议把评估扩展成两个实验，并改投 UIST。先回信确认，时间表周末再排。',
        "He suggests two studies for the evaluation and aiming for UIST instead. Replied to confirm; I'll redo the schedule at the weekend.",
        '評価を 2 つの実験に広げ、UIST を目指すよう勧められた。まず了承の返信を送り、スケジュールは週末に組み直す。',
      ]),
    },
    'user',
    Math.min(clock.at(-1, 21, 30), clock.now),
  )

  seedNotes(clock).forEach((note, index) => {
    const id = store.nextId('note')
    store.notes.set(id, {
      id,
      scope: note.scope,
      body: text(note.body),
      position: index,
      origin: note.origin,
      level: PrivacyLevel.L1,
      basis: note.origin === 'user' ? 'user' : 'rule:migration',
      createdAt: note.createdAt,
      updatedAt: note.createdAt,
    })
  })

  for (const memory of seedMemories(clock)) {
    const origin = memory.origin === 'agent' ? run(memory.age) : memory.origin
    const { row } = createMemory(
      store,
      {
        category: memory.category,
        section: text(memory.section),
        text: text(memory.text),
        attributes: memory.attributes,
        sourceDays: memory.origin === 'import' ? [clock.dayString(clock.ago(memory.age + 2)), clock.dayString(clock.ago(memory.age))] : [],
        privacy: memory.origin === 'agent' ? inherited(memory.level) : fixed(memory.level, memory.origin === 'user' ? 'user' : 'rule:migration'),
      },
      origin,
      clock.ago(memory.age),
    )
    if (memory.key) memoryIds.set(memory.key, row.id)
    const links = memory.evidence.map((evidence) => ({ target: target(evidence), role: evidence.role === 'key' ? EvidenceRole.KEY : EvidenceRole.COVERAGE }))
    store.addLinks({ kind: 'memory', id: row.id }, links, origin, row.createdAt)
  }
  reviseMemories(context)
  seedPeople(context)
  if (scale === 'large') seedBulk(context)

  // 删掉昨天下午的一个时刻：它是一条记忆与一条活动的关键证据之一，两者都还有别的关键证据，所以保留下来，那条来源显示为"已删除"。
  const moment = store.observations.get('preview-erased')?.time
  if (moment !== undefined) erase(store, moment - 0.5, moment + 0.5)
}

/** 创建之后发生的事：模型的改写、用户的确认与修改、撤下、合并。 */
function reviseMemories({ store, clock, text, memory, run }: SeedContext): void {
  const rewrite = (key: string, wording: Tri, age: number, floor: SeedLevel = null) => {
    updateMemory(store, memory(key), { text: text(wording) }, run(age), clock.ago(age))
    const { privacy } = store.memories.get(memory(key))!
    privacy.floor = Math.max(privacy.floor, levelOf(floor))
  }
  rewrite('status', ['这两周主要在做 Lumen 的离线同步', "The last two weeks have gone mostly to Lumen's offline sync", 'この 2 週間は主に Lumen のオフライン同期を進めている'], 4.3)
  rewrite(
    'status',
    [
      '这几周主要精力在 Lumen 的离线同步和 UIST 论文修改上，另外抽空推进官网改版与 Orbit 的标注',
      "Recent weeks have gone mostly to Lumen's offline sync and revising the UIST paper, with the lab website redesign and Orbit's labelling fitted in around them",
      'ここ数週間は Lumen のオフライン同期と UIST 論文の修正が中心で、合間に研究室サイトの改修と Orbit のラベリングを進めている',
    ],
    0.11,
  )
  rewrite(
    'sync-queue',
    [
      '正在实现离线同步队列，变更按混合逻辑时钟排序；入队与合并逻辑已经写完',
      'Building the offline sync queue, with changes ordered by a hybrid logical clock; the enqueue and merge logic is written',
      'オフライン同期キューを実装中。変更はハイブリッド論理クロックで順序づける。キューへの追加とマージの処理は書き終えた',
    ],
    0.9,
  )
  rewrite(
    'orbit-name',
    [
      '项目原名 Atlas，因为和别的项目重名，11 月初改名为 Orbit',
      'The project was called Atlas until early November, when it was renamed Orbit because the old name clashed with another project',
      'プロジェクトは当初 Atlas という名前だったが、ほかのプロジェクトと重なるため 11 月初めに Orbit に改名した',
    ],
    2.2,
  )
  rewrite(
    'sleep',
    [
      '最近经常凌晨 1 点后才睡，白天容易犯困',
      'Has often been going to bed after 1 am lately and feels drowsy during the day',
      '最近は午前 1 時過ぎに寝ることが多く、日中に眠くなりやすい',
    ],
    0.6,
    2,
  )

  confirmMemory(store, memory('morning-coding'), clock.ago(5.1))
  confirmMemory(store, memory('site-deadline'), clock.ago(1.3))

  const edit = (key: string, wording: Tri, age: number) => updateMemory(store, memory(key), { text: text(wording) }, 'user', clock.ago(age))
  edit('testflight', ['计划 12 月中旬发出 TestFlight 内测版', 'Aiming to ship a TestFlight beta in mid-December', '12 月中旬に TestFlight のベータ版を出す予定'], 1.6)
  edit(
    'no-phd',
    ['经过考虑，决定不读博士，毕业后直接工作', 'After thinking it over, decided not to pursue a PhD and to take a job after graduating', 'よく考えた結果、博士課程には進まず、修了後に就職することにした'],
    8.5,
  )
  edit(
    'dinner',
    [
      '周五晚上 7 点和小林、健二他们四个人吃饭，餐厅已订位',
      'Dinner for four with Lin, Kenji and others on Friday at 7 pm; the table is booked',
      '金曜 19 時に林さん、健二さんたちと 4 人で食事。お店は予約済み',
    ],
    0.3,
  )

  retireMemory(store, memory('retired-goal'), run(6.4), clock.ago(6.4))
  retireMemory(store, memory('retired-health'), run(3.2), clock.ago(3.2))
  retireMemory(store, memory('retired-work'), run(11.5), clock.ago(11.5))
  mergeMemories(store, memory('protocol'), [memory('protocol-old')], run(0.85), clock.ago(0.85))
}
