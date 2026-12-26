/** 内容与契约里的消息互相转换。 */
import type { MessageInitShape } from '@bufbuild/protobuf'
import { timestampFromMs, type Timestamp } from '@bufbuild/protobuf/wkt'
import type { ObservationBlockSchema } from '@/gen/amai/v1/observation_pb'
import type { ActivityRecordSchema, EvidenceLinkSchema, EvidenceTargetSchema, MemoryRecordSchema, PersonRecordSchema } from '@/gen/amai/v1/records_pb'
import type { EvidenceTarget } from '@/gen/amai/v1/records_pb'
import { MemoryStatus } from '@/gen/amai/v1/records_pb'
import { PrivacyLevel } from '@/gen/amai/v1/common_pb'
import { isUserProtected } from './domain/memories'
import { mergedView } from './domain/people'
import type { ActivityRow, BlockRow, LinkRow, MemoryRow, ObservationRow, PersonRow, Store, Target } from './store'

/** 时刻可以比毫秒更细：删除时段的边界要落在两条记录之间。 */
export const millis = (time: Timestamp): number => Number(time.seconds) * 1000 + time.nanos / 1e6
export const stamp = (time: number): Timestamp => timestampFromMs(Math.round(time))

export function activityRecord(store: Store, row: ActivityRow): MessageInitShape<typeof ActivityRecordSchema> {
  return {
    id: row.id,
    day: row.day,
    startTime: stamp(row.start),
    endTime: stamp(row.end),
    title: row.title,
    summary: row.summary,
    category: row.category,
    apps: [...row.apps],
    ...(row.confidence === undefined ? {} : { confidence: row.confidence }),
    origin: row.origin,
    status: 'closed',
    ...(row.userEditedAt === undefined ? {} : { userEditedAt: stamp(row.userEditedAt) }),
    privacyLevel: store.derivedLevel({ kind: 'activity', id: row.id }),
    privacyBasis: row.privacy.basis,
    createTime: stamp(row.createdAt),
    updateTime: stamp(row.updatedAt),
    ...(row.topics ? { topics: { categories: [...row.topics.categories], byUser: row.topics.byUser } } : {}),
  }
}

export function memoryRecord(store: Store, row: MemoryRow): MessageInitShape<typeof MemoryRecordSchema> {
  return {
    id: row.id,
    category: row.category,
    ...(row.section === undefined ? {} : { section: row.section }),
    text: row.text,
    attributes: { ...row.attributes },
    sourceDays: [...row.sourceDays],
    position: row.position,
    status: row.status,
    ...(row.mergedInto === undefined ? {} : { mergedInto: row.mergedInto }),
    origin: row.origin,
    ...(row.confirmedAt === undefined ? {} : { confirmTime: stamp(row.confirmedAt) }),
    ...(row.userEditedAt === undefined ? {} : { userEditedAt: stamp(row.userEditedAt) }),
    privacyLevel: row.status === MemoryStatus.MERGED ? row.privacy.level || row.privacy.floor : store.derivedLevel({ kind: 'memory', id: row.id }),
    privacyBasis: row.privacy.basis,
    createTime: stamp(row.createdAt),
    updateTime: stamp(row.updatedAt),
    userProtected: isUserProtected(row),
  }
}

export function personRecord(store: Store, row: PersonRow): MessageInitShape<typeof PersonRecordSchema> {
  const { aliases, attributes, mergedIds, level } = mergedView(store, row)
  return {
    id: row.id,
    displayName: row.displayName,
    aliases,
    attributes,
    status: row.status,
    ...(row.mergedInto === undefined ? {} : { mergedInto: row.mergedInto }),
    mergedIds,
    origin: row.origin,
    ...(row.userEditedAt === undefined ? {} : { userEditedAt: stamp(row.userEditedAt) }),
    privacyLevel: level,
    privacyBasis: row.privacy.basis,
    createTime: stamp(row.createdAt),
    updateTime: stamp(row.updatedAt),
    userProtected: row.origin === 'user' || row.userEditedAt !== undefined,
  }
}

export function evidenceTarget(target: Target): MessageInitShape<typeof EvidenceTargetSchema> {
  switch (target.kind) {
    case 'activity':
      return { target: { case: 'activityId', value: target.id } }
    case 'observation':
      return { target: { case: 'observationId', value: target.id } }
    case 'block':
      return { target: { case: 'blockId', value: target.id } }
  }
}

export function targetOf({ target }: EvidenceTarget): Target | undefined {
  switch (target.case) {
    case 'activityId':
      return { kind: 'activity', id: target.value }
    case 'observationId':
      return { kind: 'observation', id: target.value }
    case 'blockId':
      return { kind: 'block', id: target.value }
    default:
      return undefined
  }
}

export function evidenceLink(link: Omit<LinkRow, 'target'> & { target: Target }): MessageInitShape<typeof EvidenceLinkSchema> {
  return { target: evidenceTarget(link.target), role: link.role, state: link.state, createdBy: link.createdBy, createTime: stamp(link.createdAt) }
}

export function observationBlock(block: BlockRow): MessageInitShape<typeof ObservationBlockSchema> {
  return {
    id: block.id,
    kind: block.kind,
    text: block.text,
    box: block.box,
    ...(block.confidence === undefined ? {} : { confidence: block.confidence }),
    privacyLevel: block.level,
    privacyBasis: block.basis,
    ...(block.role === undefined ? {} : { role: block.role }),
    editable: block.role === 'AXTextArea',
  }
}

export function disclosure(store: Store, row: ObservationRow) {
  const levels = [row.context.appLevel, ...(row.context.title === undefined ? [] : [row.context.titleLevel]), ...[...row.blocks, ...row.axBlocks].map((block) => block.level)]
  return { maxLevel: store.observationLevel(row), includesUnclassified: levels.includes(PrivacyLevel.UNSPECIFIED) }
}
