/** 检查内容很多时的排版：几百条记忆、几十份人物档案与一天几十条的活动，都是编号的占位句子，没有任何含义。 */
import { saveActivity } from '../domain/activities'
import { createMemory } from '../domain/memories'
import { createPerson } from '../domain/people'
import { inherited, type SeedContext } from '.'
import type { Text, Tri } from './text'

export function seedBulk({ store, clock, text, run }: SeedContext): void {
  // 与更早几天里密集的屏幕记录（plan.ts）对应：每一刻钟一条。
  for (let day = 6; day >= 4; day -= 1) {
    for (let index = 0; index < 50; index += 1) {
      const start = clock.at(-day, 8, 0) + index * 15 * 60_000
      const number = (6 - day) * 50 + index + 1
      const content = {
        id: undefined,
        day: clock.dayString(start),
        start,
        end: start + (index % 6 === 5 ? 20 : 15) * 60_000,
        title: text([`占位的活动 ${number}`, `Sample activity ${number}`, `サンプルのアクティビティ ${number}`]),
        summary: text([
          `这是第 ${number} 条占位的摘要${index % 4 === 0 ? '，特意写得长一些：一天里有很多条活动时，长短不一的摘要排在一起应当仍然容易浏览' : ''}。`,
          `Placeholder summary no. ${number}${index % 4 === 0 ? ', deliberately longer: summaries of different lengths should still be easy to scan on a busy day' : ''}.`,
          `仮の要約 ${number}${index % 4 === 0 ? '。わざと長くしてある。アクティビティの多い日でも、長さの違う要約が並んで読みやすいこと' : ''}。`,
        ]),
        category: 'work',
        apps: [['com.apple.dt.Xcode'], ['com.apple.Safari', 'com.tinyspeck.slackmacgap'], ['com.microsoft.VSCode']][index % 3]!,
        confidence: 0.8,
        privacy: inherited(1),
      }
      saveActivity(store, content, run(day), content.end)
    }
  }

  let serial = 0
  const add = (category: string, section: Text, wording: Tri, attributes: Record<string, string> = {}) => {
    serial += 1
    const age = 0.3 + serial * 0.11
    return createMemory(store, { category, section: text(section), text: text(wording), attributes, privacy: inherited(1) }, run(age), clock.ago(age)).row
  }

  ;[40, 24, 16, 12, 9, 7, 6, 5, 4, 3, 3].forEach((count, project) => {
    const name: Tri = [`合成项目 ${project + 1}`, `Sample project ${project + 1}`, `サンプル計画 ${project + 1}`]
    for (let index = 1; index <= count; index += 1) {
      const lead: Tri = index % 7 === 0 ? ['〔决策〕', '[Decision] ', '〔決定〕'] : index % 11 === 0 ? ['〔待解决〕', '[Open] ', '〔未解決〕'] : ['', '', '']
      add('work', name, [
        `${lead[0]}${name[0]}的第 ${index} 件事：这是一句用来检查排版的占位文字，长度和平常的记忆差不多`,
        `${lead[1]}Item ${index} of ${name[1]}: a placeholder sentence about as long as an ordinary memory, used to check layout`,
        `${lead[2]}${name[2]}の ${index} 件目：レイアウト確認用の文章で、ふだんの記憶と同じくらいの長さ`,
      ])
    }
  })

  const fill = (category: string, sections: readonly Tri[], count: number, wording: (index: number) => Tri) => {
    for (let index = 1; index <= count; index += 1) add(category, sections[index % sections.length]!, wording(index))
  }
  fill('general', [['基本信息', 'Basic information', '基本情報'], ['个人偏好', 'Preferences', '好み'], ['其他', 'Other', 'その他']], 36, (index) => [
    `占位的个人信息第 ${index} 条${index % 5 === 0 ? '，这一条特意写得长一些，用来看一张卡片里长短不一的条目排在一起是什么样子' : ''}`,
    `Placeholder profile fact ${index}${index % 5 === 0 ? ', deliberately longer to see how entries of different lengths sit together in one card' : ''}`,
    `プロフィールの仮の項目 ${index}${index % 5 === 0 ? '。長さの違う項目が 1 枚のカードに並んだときの見え方を確かめるため、わざと長くしてある' : ''}`,
  ])
  fill('goals', [['长期目标', 'Long-term goals', '長期目標'], ['计划', 'Plans', '計画'], ['决策', 'Decisions', '決定'], ['已完成', 'Completed', '達成済み']], 28, (index) => [
    `占位的目标第 ${index} 条`,
    `Placeholder goal ${index}`,
    `仮の目標 ${index}`,
  ])
  fill('health', [['基本指标', 'Basic metrics', '基本指標'], ['健康关注', 'Health concerns', '気になること'], ['运动与饮食', 'Exercise and diet', '運動と食事']], 27, (index) => [
    `占位的健康记录第 ${index} 条`,
    `Placeholder health note ${index}`,
    `仮の健康メモ ${index}`,
  ])
  for (let index = 1; index <= 30; index += 1) {
    const amount = 1000 + index * 370
    const grouped = amount.toLocaleString('en')
    const date = clock.dayString(clock.day(-(index + 13)))
    // 一半把金额与日期写在句子里，一半只有写入时补上的标注：两种都要排得整齐。
    const wording: Tri =
      index % 2 === 0
        ? [`${date} 占位的一笔支出 ${grouped} 日元`, `Placeholder expense of ${grouped} yen on ${date}`, `${date} に仮の支出 ${grouped} 円`]
        : [
            `占位的一笔支出第 ${index} 笔（交易日 ${date}）〔${amount} JPY〕`,
            `Placeholder expense no. ${index} (transaction date ${date})〔${amount} JPY〕`,
            `仮の支出 ${index} 件目（取引日 ${date}）〔${amount} JPY〕`,
          ]
    add('finance', ['支出', 'Expenses', '支出'], wording, { amount: String(amount), cur: 'JPY', txn: date })
  }
  for (let index = 1; index <= 5; index += 1) {
    const amount = 50_000 * index + 1234
    const date = clock.dayString(clock.day(-index))
    add(
      'finance',
      ['资产', 'Assets', '資産'],
      [`占位的账户 ${index}（截至 ${date}）〔${amount} JPY〕`, `Placeholder account ${index} (as of ${date})〔${amount} JPY〕`, `仮の口座 ${index}（${date} 時点）〔${amount} JPY〕`],
      { amount: String(amount), cur: 'JPY', asof: date },
    )
  }
  const relations: Tri = ['关系', 'Relationships', '人間関係']
  fill('social', [relations, ['重要交流', 'Key conversations', '重要なやりとり'], ['约定', 'Commitments', '約束']], 60, (index) => [
    `占位的社交记忆第 ${index} 条，没有关联到任何人`,
    `Placeholder social memory ${index}, not linked to anyone`,
    `仮のソーシャル記憶 ${index}。誰にも関連付けられていない`,
  ])
  for (let index = 1; index <= 40; index += 1) {
    const memory = add('social', relations, [`占位人物 ${index} 是一位虚构的联系人`, `Sample person ${index} is a made-up contact`, `サンプル人物 ${index} は架空の知り合い`])
    const age = 1 + index * 0.2
    createPerson(
      store,
      {
        displayName: text([`占位人物 ${index}`, `Sample Person ${index}`, `サンプル人物 ${index}`]),
        aliases: index % 4 === 0 ? [text([`别名 ${index}`, `Alias ${index}`, `別名 ${index}`])] : [],
        attributes: index % 3 === 0 ? {} : { relationship: text(['虚构的联系人', 'Made-up contact', '架空の知り合い']) },
        privacy: inherited(1),
      },
      { memories: [memory.id] },
      run(age),
      clock.ago(age),
    )
  }
}
