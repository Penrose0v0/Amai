import { Code, ConnectError } from '@connectrpc/connect'
import { PrivacyLevel } from '@/gen/amai/v1/common_pb'
import type { ActivityRow, DerivedLevel, Store } from '../store'

export interface ActivityInput {
  id: string | undefined
  day: string
  start: number
  end: number
  title: string
  summary: string
  category: string
  apps: readonly string[]
  confidence: number | undefined
  /** 新建时的等级；修改已有的活动不改变等级。 */
  privacy: DerivedLevel
}

/** 新建，或修改已有的一条。用户的修改让它从此不被自动改写。 */
export function saveActivity(store: Store, input: ActivityInput, author: string, now: number): ActivityRow {
  if (input.end < input.start) throw new ConnectError('activity ends before it starts', Code.InvalidArgument)
  const { id, privacy, ...content } = input
  const existing = id === undefined ? undefined : store.activities.get(id)
  if (id !== undefined && !existing) throw new ConnectError('activity not found', Code.NotFound)
  if (existing) {
    const { day, start, end, title, summary, category, apps, confidence } = content
    Object.assign(existing, { day, start, end, title, summary, category, apps, confidence, updatedAt: now })
    if (author === 'user') existing.userEditedAt = now
    return existing
  }
  const row: ActivityRow = {
    ...content,
    id: store.nextId('activity'),
    serial: store.nextSerial(),
    origin: author,
    userEditedAt: undefined,
    privacy: author === 'user' && privacy.level === PrivacyLevel.UNSPECIFIED ? { ...privacy, basis: 'user' } : privacy,
    topics: undefined,
    createdAt: now,
    updatedAt: now,
  }
  store.activities.set(row.id, row)
  return row
}
