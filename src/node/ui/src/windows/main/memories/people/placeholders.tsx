/** 人物部分的占位，参数是定好的（types.ts）。各个组件做好之后从 index.ts 换掉，最后删除这个文件。 */
import { Unfinished } from '@/components/unfinished'
import type { NewPersonDialogProps, PeopleSearchResultsProps, PeopleSectionProps, PersonInspectorProps, RelatedPeopleProps } from './types'

export function PeopleSection(_props: PeopleSectionProps) {
  return <Unfinished file="main/memories/people" />
}

export function PersonInspector(_props: PersonInspectorProps) {
  return <Unfinished file="main/memories/people" />
}

export function RelatedPeople(_props: RelatedPeopleProps) {
  return null
}

export function PeopleSearchResults(_props: PeopleSearchResultsProps) {
  return null
}

export function NewPersonDialog(_props: NewPersonDialogProps) {
  return null
}
