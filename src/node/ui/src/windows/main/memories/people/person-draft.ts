/** 新建或编辑一份档案时填写的内容，以及由它得出要写入什么。能在发出之前看出来的问题先说明，不必让 Hub 来拒绝。 */
import type { PersonRecord } from '@/gen/amai/v1/records_pb'
import { t } from '@/lib/i18n'
import { attributeFields, type AttributeField } from '../attribute-fields'
import { cleanAliases, cleanName, customAttributes, nameKey, RECOMMENDED_ATTRIBUTES } from './person-text'

/** 可以增减的一行别名。标识只用来认出是哪一行。 */
export interface AliasRow {
  id: number
  text: string
}

export interface PersonDraft {
  name: string
  aliases: readonly AliasRow[]
  /** 有固定名称的几项，按它们的键。 */
  recommended: Readonly<Record<string, string>>
  /** 自己起名的几项。 */
  custom: readonly AttributeField[]
}

export function draftOf(person?: PersonRecord): PersonDraft {
  const { displayName: name = '', aliases = [], attributes = {} } = person ?? {}
  return {
    name,
    aliases: aliases.map((text, id) => ({ id, text })),
    recommended: Object.fromEntries(RECOMMENDED_ATTRIBUTES.map((key) => [key, attributes[key] ?? ''])),
    custom: attributeFields(Object.fromEntries(customAttributes(attributes).map((key) => [key, attributes[key] ?? '']))),
  }
}

/** 哪几行别名是并入的旧档案的名称。Hub 总是留着它们：在这里去掉不会有任何效果，只有撤销那次合并才行。 */
export function rowsNamedAfter(absorbed: readonly PersonRecord[], person?: PersonRecord): ReadonlySet<number> {
  const names = new Set(absorbed.map(({ displayName }) => nameKey(displayName)))
  return new Set(person?.aliases.flatMap((alias, id) => (names.has(nameKey(alias)) ? [id] : [])))
}

/** 整理过的填写内容，也就是要写入的样子。 */
export interface PersonProfile {
  displayName: string
  aliases: string[]
  attributes: Record<string, string>
}

export interface DraftProblem {
  message: string
  /** 出在哪一格：名称，或自己起名的某一行。 */
  at: 'name' | number
}

export function readDraft(draft: PersonDraft): PersonProfile | DraftProblem {
  const displayName = cleanName(draft.name)
  if (displayName === '') return { message: t('名称不能为空。'), at: 'name' }
  // Hub 把键存成小写，这里先按同样的规则比较："Team"和"team"是同一项。
  const custom = draft.custom.map(({ id, name, value }) => ({ id, key: name.trim().toLowerCase(), value })).filter(({ key }) => key !== '')
  const taken = new Set<string>(RECOMMENDED_ATTRIBUTES)
  for (const { id, key } of custom) {
    if (taken.has(key)) return { message: t('有两个字段用了同一个名字。'), at: id }
    taken.add(key)
  }
  const values = [...Object.entries(draft.recommended), ...custom.map(({ key, value }) => [key, value] as const)]
  return {
    displayName,
    aliases: cleanAliases(draft.aliases.map(({ text }) => text), displayName),
    // 值留空就是去掉这一项。
    attributes: Object.fromEntries(values.map(([key, value]) => [key, value.trim()] as const).filter(([, value]) => value !== '')),
  }
}

/** 改动过的部分。没有改动时为空：不写入，免得留下一条什么都没变的修改记录。 */
export function changesFrom(person: PersonRecord, profile: PersonProfile): Partial<PersonProfile> | undefined {
  const changes: Partial<PersonProfile> = {
    ...(profile.displayName === person.displayName ? {} : { displayName: profile.displayName }),
    ...(sameList(profile.aliases, person.aliases) ? {} : { aliases: profile.aliases }),
    ...(sameAttributes(profile.attributes, person.attributes) ? {} : { attributes: profile.attributes }),
  }
  return Object.keys(changes).length > 0 ? changes : undefined
}

const sameList = (a: readonly string[], b: readonly string[]): boolean => a.length === b.length && a.every((item, index) => item === b[index])

const sameAttributes = (a: Readonly<Record<string, string>>, b: Readonly<Record<string, string>>): boolean =>
  sameList(Object.keys(a).sort(), Object.keys(b).sort()) && Object.keys(a).every((key) => a[key] === b[key])
