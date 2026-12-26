/**
 * 一份档案怎么写成文字：名称、关系与机构、各项信息、受保护的原因。
 *
 * 只用档案里已有的字段，不推断任何关系：同名不等于同一个人，同一个人也可能有好几种称呼，谁是谁由 Hub 给出。
 */
import type { PersonOverview } from '@/gen/amai/v1/people_pb'
import type { PersonRecord } from '@/gen/amai/v1/records_pb'
import { formatMonthDay, relativeDayName, toDate } from '@/lib/format'
import { t } from '@/lib/i18n'

const folded = (text: string): string => text.normalize('NFKC').toLowerCase()

// 名称

/** 比较名称用的键，与 Hub 的规则相同（src/hub/internal/store/person_models.go）：不分大小写、全角半角与空格。 */
export const nameKey = (name: string): string => folded(name).replace(/\s+/g, '')

/** 去掉首尾的空白，中间连续的并成一个空格。 */
export const cleanName = (name: string): string => name.trim().replace(/\s+/g, ' ')

/** 去掉空的、与名称相同的、彼此重复的别名，保持顺序。 */
export function cleanAliases(aliases: readonly string[], displayName: string): string[] {
  const seen = new Set(['', nameKey(displayName)])
  return aliases.map(cleanName).filter((alias) => {
    const key = nameKey(alias)
    return !seen.has(key) && seen.add(key)
  })
}

const namesOf = ({ displayName, aliases }: PersonRecord): string[] => [displayName, ...aliases]

/** 有没有另一份档案用着这个名称（名称或别名）。只用来提醒。 */
export function isNameTaken(name: string, people: readonly PersonOverview[], exceptId?: string): boolean {
  const key = nameKey(name)
  return key !== '' && people.some(({ person }) => person && person.id !== exceptId && namesOf(person).some((other) => nameKey(other) === key))
}

/** "甲、乙、丙"：分隔符随界面语言。 */
export const listNames = (names: readonly string[]): string => names.join(t('、'))

const graphemes = new Intl.Segmenter()
const firstCharacter = (text: string): string => graphemes.segment(text)[Symbol.iterator]().next().value?.segment ?? ''

/** 圆形标记里的字：拉丁字母的名称取首尾两个词的首字母（"Mia Chen" → "MC"），其余的取第一个字（"佐藤 诚" → "佐"）。 */
export function initials(name: string): string {
  const first = firstCharacter(name.trim())
  if (!/^[a-z]$/i.test(first)) return first || '?'
  const words = name.split(/[\s.-]+/).filter((word) => /^\p{Letter}/u.test(word))
  return (first + (words.length > 1 ? firstCharacter(words.at(-1)!) : '')).toUpperCase()
}

// 各项信息

/** 有固定名称的几项，按显示的顺序。其余的项由用户自己起名，名称原样显示。 */
export const RECOMMENDED_ATTRIBUTES = ['relationship', 'organization', 'role', 'location', 'contact', 'note'] as const

const isRecommended = (key: string): boolean => RECOMMENDED_ATTRIBUTES.some((recommended) => recommended === key)

export function attributeLabel(key: string): string {
  switch (key) {
    case 'relationship':
      return t('关系')
    case 'organization':
      return t('机构')
    case 'role':
      return t('职务')
    case 'location':
      return t('所在地')
    case 'contact':
      return t('联系方式')
    case 'note':
      return t('备注')
    default:
      return key
  }
}

/** 自己起名的那几项，按字母顺序：档案里没有先后。 */
export const customAttributes = (attributes: PersonRecord['attributes']): string[] =>
  Object.keys(attributes)
    .filter((key) => !isRecommended(key))
    .sort()

export function attributeRows(attributes: PersonRecord['attributes']): { key: string; label: string; value: string }[] {
  return [...RECOMMENDED_ATTRIBUTES, ...customAttributes(attributes)].flatMap((key) => {
    const value = attributes[key]
    return value ? [{ key, label: attributeLabel(key), value }] : []
  })
}

/** 名称下面的一行："导师 · 东都大学"。两项都没有时为空。 */
export function personSubtitle({ attributes }: Pick<PersonRecord, 'attributes'>): string | undefined {
  return [attributes['relationship'], attributes['organization']].map((value) => value?.trim()).filter(Boolean).join(' · ') || undefined
}

/** 菜单与单选里的一项：名称加上关系与机构，同名的人靠它分清。 */
export function personTitle(person: PersonRecord): string {
  const subtitle = personSubtitle(person)
  return subtitle ? t('{0}（{1}）', person.displayName, subtitle) : person.displayName
}

/** 候选人物名称下面的一行：别名，以及关系与机构。 */
export function candidateDetail(person: PersonRecord): string | undefined {
  return [listNames(person.aliases), personSubtitle(person)].filter(Boolean).join(' · ') || undefined
}

/** 名称、别名与各项信息里含有这段文字的。只是从已经列出的档案里挑，不做任何判断。 */
export function filterPeople(people: readonly PersonOverview[], query: string): PersonOverview[] {
  const needle = folded(query.trim())
  return people.filter(({ person }) => person && [...namesOf(person), ...Object.values(person.attributes)].some((text) => folded(text).includes(needle)))
}

/** 这份档案为什么受用户的保护；不受保护时为空。 */
export function protectionReasons({ origin, userEditedAt }: PersonRecord): string[] {
  return [origin === 'user' ? t('你建的') : '', userEditedAt ? t('你改过') : ''].filter(Boolean)
}

// 数量

export const peopleCount = (count: number): string => (count === 1 ? t('1 位') : t('{0} 位', count))

/** "12 条记忆 · 最近 12月5日"；没有关联记忆时照实说。 */
export function overviewCaption({ memoryCount, lastMemoryTime }: PersonOverview): string {
  const latest = toDate(lastMemoryTime)
  if (memoryCount === 0 || !latest) return t('还没有关联的记忆')
  const day = relativeDayName(latest) ?? formatMonthDay(latest)
  return memoryCount === 1 ? t('1 条记忆 · 最近 {0}', day) : t('{0} 条记忆 · 最近 {1}', memoryCount, day)
}
