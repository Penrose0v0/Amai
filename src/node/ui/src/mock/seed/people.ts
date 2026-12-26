/** 人物档案与它们关联的记忆。名字都是编的；谁关联了哪条记忆是这里直接写下的，不是从文字里认出来的。 */
import { createPerson, mergePeople, proposeMerge, updatePerson } from '../domain/people'
import type { SeedContext } from '.'
import { fixed, inherited } from '.'
import type { Tri } from './text'

export function seedPeople({ store, clock, text, memory, target, run }: SeedContext): void {
  const values = (attributes: Record<string, Tri>) => Object.fromEntries(Object.entries(attributes).map(([key, value]) => [key, text(value)]))
  /** Amai 整理时建的档案：等级是它声明的下限，再与来源取高。 */
  const found = (name: Tri, attributes: Record<string, Tri>, age: number, memories: string[], more: { aliases?: Tri[]; sources?: Parameters<typeof target>[0][] } = {}) =>
    createPerson(
      store,
      { displayName: text(name), aliases: (more.aliases ?? []).map(text), attributes: values(attributes), privacy: inherited(1) },
      { sources: (more.sources ?? []).map(target), memories: memories.map(memory) },
      run(age),
      clock.ago(age),
    )
  const lab: Tri = ['东都大学 人机交互实验室', 'HCI Lab, Toto University', '東都大学 HCI 研究室']

  // 导师：好几个称呼，在社交、工作、综合、目标四个分类里都有记忆；用户后来补了一条备注（档案从此受保护）。
  const sato = found(
    ['佐藤 诚', 'Makoto Sato', '佐藤 誠'],
    { relationship: ['导师', 'Advisor', '指導教員'], organization: lab, role: ['教授', 'Professor', '教授'] },
    10.5,
    ['sato-relation', 'sato-talk', 'site-deadline', 'key-people', 'uist-plan'],
    {
      aliases: [
        ['佐藤教授', 'Prof. Sato', '佐藤先生'],
        ['佐藤老师', 'Sato-sensei', '佐藤教授'],
      ],
      sources: [
        { kind: 'activity', key: 'y-mail', role: 'key' },
        { kind: 'block', observation: 'preview-advisor-mail', index: 0, role: 'key' },
      ],
    },
  )
  updatePerson(
    store,
    sato.id,
    {
      aliases: [...sato.aliases, 'Sato Makoto'],
      attributes: {
        ...sato.attributes,
        contact: 'sato@hci-lab.example',
        note: text([
          '每两周周四下午面谈一次；找他邮件比 Slack 快。',
          'We meet every other Thursday afternoon; email reaches him faster than Slack.',
          '隔週木曜の午後に面談。Slack よりメールのほうが返信が早い。',
        ]),
        office: text(['3 号馆 512 室', 'Building 3, Room 512', '3 号館 512 号室']),
      },
    },
    'user',
    clock.ago(2.3),
  )

  // 合作者：Slack 里的"米娅"，与从邮件签名里记下的"Mia Chen"是两份档案——Amai 建议合并，等用户确认。
  const mia = found(
    ['米娅', 'Mia', 'ミア'],
    { relationship: ['Lumen 的合作者', 'Collaborator on Lumen', 'Lumen の共同開発者'], role: ['Android 开发', 'Android developer', 'Android 開発'] },
    6.8,
    ['mia-relation', 'mia-promise', 'protocol', 'key-people'],
    { sources: [{ kind: 'block', observation: 'preview-slack-dm', index: 0, role: 'key' }] },
  )
  const miaChen = found(['Mia Chen', 'Mia Chen', 'Mia Chen'], { contact: ['mia.chen@lumen-lab.example', 'mia.chen@lumen-lab.example', 'mia.chen@lumen-lab.example'] }, 0.5, ['mia-mail'])
  proposeMerge(
    store,
    mia.id,
    miaChen.id,
    text([
      '两份档案都与 Lumen 的 Android 客户端有关；邮件的署名是 Mia Chen，Slack 里的显示名是米娅。',
      "Both profiles are tied to Lumen's Android client; the emails are signed Mia Chen and the Slack display name is Mia.",
      'どちらも Lumen の Android クライアントに関わっている。メールの署名は Mia Chen、Slack の表示名はミア。',
    ]),
    run(0.45),
    clock.ago(0.45),
  )

  // 同实验室的博士生：早先只记了名字的一份旧档案，已经由用户并进来（人物页上可以撤销）。
  const kenji = found(
    ['高桥 健二', 'Kenji Takahashi', '高橋 健二'],
    { relationship: ['同实验室的博士生', 'PhD student in the same lab', '同じ研究室の博士課程の学生'], organization: lab },
    8.1,
    ['kenji-relation', 'orbit-review'],
    { sources: [{ kind: 'activity', key: 'd2-chat', role: 'key' }] },
  )
  const kenjiOld = found(['健二', 'Kenji', '健二さん'], {}, 1.9, ['dinner'])
  mergePeople(store, kenji.id, kenjiOld.id, 0n, clock.ago(1.2))

  // 用户自己建的一份。
  createPerson(
    store,
    {
      displayName: text(['林 悠', 'Lin Yu', '林 悠']),
      aliases: [text(['小林', 'Lin', '林さん'])],
      attributes: values({ relationship: ['大学时的朋友', 'Friend from undergraduate days', '学部時代の友人'], location: ['大阪', 'Osaka', '大阪'] }),
      privacy: fixed(1, 'user'),
    },
    { memories: [memory('lin-relation'), memory('dinner')] },
    'user',
    clock.ago(16.4),
  )

  // 两位同名的人：一位是一起做标注的本科生，一位是房东。同名不等于同一个人，各有各的档案与记忆。
  const tanaka: Tri = ['田中 大辅', 'Daisuke Tanaka', '田中 大輔']
  found(tanaka, { relationship: ['一起做标注的本科生', 'Undergraduate helping with labelling', 'ラベリングを手伝っている学部生'], organization: lab }, 1.4, ['orbit-review'])
  found(tanaka, { relationship: ['房东', 'Landlord', '大家'] }, 9.8, ['rent'])
}
