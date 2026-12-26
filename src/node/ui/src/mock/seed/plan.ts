/** 什么时候看到了哪个窗口。除了平常的几天，还特意放进界面需要处理的各种边界情况，它们的标识以 `preview-` 开头、名字即含义。 */
import type { ImageState } from '../store'
import type { SeedClock } from './clock'
import * as scenes from './scenes'
import type { Scene } from './scenes'
import type { SeedLevel, Text } from './text'

export interface SeedShot {
  id: string
  time: number
  scene: Scene
  image: ImageState
  /** 只记下切换应用的那一种没有窗口内容。 */
  scope: 'window' | 'app'
  redactionCount: number
  truncated: boolean
  /** 辅助功能读到的内容，以及键盘焦点落在第几块。 */
  ax: { blocks: readonly { text: Text; role: string; level: SeedLevel; box: readonly [number, number, number, number] }[]; focus: number } | undefined
}

export function seedShots(clock: SeedClock, large: boolean): SeedShot[] {
  const shots: SeedShot[] = []
  /** `count` 只取场景的前几行：同一个窗口在不同时刻写到、滚到了不同的位置。 */
  const add = (time: number, scene: Scene, count?: number, options: Partial<Omit<SeedShot, 'time' | 'scene'>> = {}) => {
    shots.push({
      id: `preview-obs-${String(shots.length + 1).padStart(2, '0')}`,
      // 不写未来的时间：今天被压得很短时，固定的秒数偏移可能越过"现在"。
      time: Math.min(time, clock.sessionEnd),
      scene: count === undefined ? scene : { ...scene, lines: scene.lines.slice(0, count) },
      image: 'stored',
      scope: 'window',
      redactionCount: 0,
      truncated: false,
      ax: undefined,
      ...options,
    })
  }
  const s = scenes

  // 二十天前：一条，图像已过期。三天前：有屏幕记录，没有活动。两天前：较短的一天。
  add(clock.at(-20, 15, 12), s.projectNames, undefined, { id: 'preview-expired', image: 'expired' })

  add(clock.at(-3, 14, 5), s.rawMembers)
  add(clock.at(-3, 14, 32), s.rawDocs)
  add(clock.at(-3, 15, 10), s.rawExportService, 8)
  add(clock.at(-3, 15, 44), s.rawTerminal, 4)
  add(clock.at(-3, 16, 20), s.rawOrbitChat)
  add(clock.at(-3, 16, 52), s.rawNotes)

  add(clock.at(-2, 10, 8), s.orbitScript, 8)
  add(clock.at(-2, 10, 45), s.orbitRun, 4)
  add(clock.at(-2, 11, 15), s.labChat, 4, { id: 'preview-lab-chat' })
  add(clock.at(-2, 11, 32), s.labChat, 5)
  add(clock.at(-2, 11, 45), s.appleDocs, 5)
  add(clock.at(-2, 12, 15), s.syncEngine, 4)
  add(clock.at(-2, 13, 50), s.figmaEditor, 6)
  add(clock.at(-2, 14, 35), s.figmaEditor, 9)
  add(clock.at(-2, 15, 5), s.paperDraft, 5)
  add(clock.at(-2, 15, 30), s.paperDraft, 9, { id: 'preview-user-level' })
  add(clock.at(-2, 15, 48), s.dinnerBooking, undefined, { id: 'preview-dinner' })
  add(clock.at(-2, 16, 12), s.labChat, 9)

  // 昨天：完整的一个工作日，09:00–22:30。
  add(clock.at(-1, 9, 6), s.syncEngine, 6)
  add(clock.at(-1, 9, 48), s.syncEngine, 12, { id: 'preview-sync-engine' })
  add(clock.at(-1, 10, 15), s.buildLog, 4)
  add(clock.at(-1, 10, 36), s.miaChat, undefined, { id: 'preview-slack-dm' })
  add(clock.at(-1, 10, 58), s.mergeTests, 7)
  add(clock.at(-1, 11, 24), s.swiftForums)
  add(clock.at(-1, 11, 55), s.mergeTests, 12, { id: 'preview-merge-tests' })
  add(clock.at(-1, 13, 22), s.crdtArticle, 5)
  // 这一条在最后被用户"删除"（见 index.ts）。
  add(clock.at(-1, 13, 58), s.syncComparison, undefined, { id: 'preview-erased' })
  add(clock.at(-1, 14, 12), s.crdtArticle, 9)
  add(clock.at(-1, 14, 58), s.siteIndex, 7)
  add(clock.at(-1, 15, 40), s.sitePreview)
  add(clock.at(-1, 16, 12), s.siteIndex, 12, { id: 'preview-site-code' })
  add(clock.at(-1, 16, 36), s.advisorMail, 7, { id: 'preview-advisor-mail' })
  add(clock.at(-1, 16, 58), s.advisorMail, 9)
  add(clock.at(-1, 20, 6), s.cardStatement, undefined, { id: 'preview-restricted' })
  add(clock.at(-1, 20, 28), s.brokerage, undefined, { id: 'preview-brokerage' })
  add(clock.at(-1, 20, 58), s.runningLog, undefined, { id: 'preview-running-log' })
  add(clock.at(-1, 21, 42), s.weeklyPlan, 7)
  add(clock.at(-1, 22, 14), s.commitLog)

  // 今天：名义上 09:10–17:30 的活动，之后还有几条没被整理的屏幕记录，一直到"现在"前几分钟。
  add(clock.today(9, 16), s.noteExporter, 7, { id: 'preview-exporter' })
  add(clock.today(9, 44), s.exportQuestion, undefined, { id: 'preview-no-image-2', image: 'none' })
  add(clock.today(10, 8), s.noteExporter, 12)

  add(clock.today(10, 26), s.labChat, 7)
  // 带辅助功能内容的一条：输入框里正在写的回复，以及键盘焦点。
  add(clock.today(10, 42), s.labChat, 10, {
    id: 'preview-ax',
    ax: {
      blocks: [
        { text: ['#实验室-日常', '#lab-general', '#研究室-全体'], role: 'AXStaticText', level: 1, box: [0.2, 0.06, 0.2, 0.03] },
        {
          text: [
            '去重脚本下午跑完，结果我放到共享盘',
            "The dedup script will finish this afternoon; I'll put the results on the shared drive",
            '重複除去のスクリプトは午後に終わるので、結果は共有ドライブに置きます',
          ],
          role: 'AXTextArea',
          level: 1,
          box: [0.2, 0.9, 0.7, 0.06],
        },
        { text: ['发送', 'Send', '送信'], role: 'AXButton', level: 0, box: [0.93, 0.9, 0.04, 0.04] },
      ],
      focus: 1,
    },
  })

  // 同一屏内容连续几分钟各记了一次：检索时合并成一条，次数大于 1。间隔用真实的秒数，不随时间线缩放。
  for (let index = 0; index < 4; index += 1) {
    add(clock.today(11, 0) + index * 60_000, s.crdtArticle, 8, { id: `preview-repeat-${index + 1}` })
  }
  add(clock.today(11, 40), s.longTitleSearch, undefined, { id: 'preview-long-title' })
  add(clock.today(12, 52), s.finderSwitch, undefined, { id: 'preview-app-switch', image: 'none', scope: 'app' })

  add(clock.today(13, 6), s.orbitScript, 12)
  add(clock.today(13, 32), s.orbitRun, undefined, { id: 'preview-orbit-run' })
  add(clock.today(13, 52), s.envDump, undefined, { id: 'preview-redacted', redactionCount: 2, truncated: true })

  add(clock.today(14, 16), s.figmaEditor, 7)
  add(clock.today(14, 44), s.figmaEditor, 10)

  add(clock.today(15, 8), s.siteIndex, 9, { id: 'preview-members' })
  // 画面上有定位不了的凭据：图像没有保存，文字（已脱敏）还在。
  add(clock.today(15, 38), s.siteSecrets, undefined, { id: 'preview-withheld', image: 'withheld', redactionCount: 2 })
  add(clock.today(16, 4), s.sitePreview)

  add(clock.today(16, 26), s.advisorMail, 8)
  add(clock.today(16, 52), s.weeklyPlan, 8, { id: 'preview-no-image-1', image: 'none' })
  add(clock.today(17, 12), s.weeklyPlan, 9)

  add(clock.tail(0.12), s.rawExportService, 12)
  add(clock.tail(0.4), s.rawDocs)
  add(clock.tail(0.7), s.rawTerminal, undefined, { id: 'preview-no-image-3', image: 'none' })
  add(clock.tail(1), s.rawNotes)

  // 与批量标注同时进行的另一件事。写在最后，前面各条按次序得到的标识不变。
  add(clock.today(13, 24), s.recordedTalk, undefined, { id: 'preview-talk' })

  if (large) {
    // 更早的几天里每隔几分钟一条，用来看几千条记录时的滚动与内存。
    const pool = [s.syncEngine, s.crdtArticle, s.orbitScript, s.labChat, s.siteIndex, s.sitePreview, s.weeklyPlan, s.figmaEditor, s.paperDraft, s.advisorMail]
    for (let day = 6; day >= 3; day -= 1) {
      for (let index = 0; index < 300; index += 1) {
        const scene = pool[(index * 7 + day) % pool.length]!
        add(clock.at(-day, 8, 0) + index * 2.5 * 60_000, scene, 3 + (index % 6), { id: `bulk-obs-${day}-${index}` })
      }
    }
  }
  // 按时间先后写入：内容块的去重以更早的那一条为准，和真实的采集顺序一致。
  return shots.sort((a, b) => a.time - b.time)
}
