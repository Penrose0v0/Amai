import { create, type MessageInitShape } from '@bufbuild/protobuf'
import { describe, expect, test } from 'vitest'
import { NodeStatusSchema, PermissionKind, PermissionState } from '@/gen/amai/node/v1/node_pb'
import { forgetProgress, moved, restoreProgress, saveProgress, stepsFor, within } from './progress'

const status = (init: MessageInitShape<typeof NodeStatusSchema>) => create(NodeStatusSchema, init)
const permissions = (state: PermissionState) => [PermissionKind.SCREEN_RECORDING, PermissionKind.ACCESSIBILITY].map((kind) => ({ kind, state }))

describe('steps', () => {
  test.each([
    ['of a new device', { permissions: permissions(PermissionState.NOT_GRANTED) }, 'welcome privacy permission memoryModel assistant done'],
    ['where nothing has to be granted', { permissions: permissions(PermissionState.NOT_REQUIRED) }, 'welcome privacy memoryModel assistant done'],
    ['before the permissions were read', {}, 'welcome privacy permission memoryModel assistant done'],
    ['of a device that uses a hub elsewhere', { permissions: permissions(PermissionState.GRANTED), hub: { remote: true } }, 'welcome privacy permission assistant done'],
  ])('%s', (_case, init, steps) => {
    expect(stepsFor(status(init)).join(' ')).toBe(steps)
  })

  test('go back and forth, and stop at both ends', () => {
    const steps = stepsFor(status({ hub: { remote: true } }))
    const at = (step: (typeof steps)[number]) => ({ step, memoryModel: 'later' }) as const
    expect(moved(steps, at('permission'), 1)).toEqual(at('assistant'))
    expect(moved(steps, at('permission'), -1)).toEqual(at('privacy'))
    expect(moved(steps, at('welcome'), -1)).toEqual(at('welcome'))
    expect(moved(steps, at('done'), 1)).toEqual(at('done'))
  })

  test('start over when the one it stopped at is gone', () => {
    const steps = stepsFor(status({ hub: { remote: true } }))
    expect(within(steps, { step: 'memoryModel', memoryModel: 'applied' })).toEqual({ step: 'welcome', memoryModel: 'undecided' })
  })
})

describe('what is remembered', () => {
  const start = { step: 'welcome', memoryModel: 'undecided' }

  test('is the step and the decision, until it is forgotten', () => {
    expect(restoreProgress()).toEqual(start)
    saveProgress({ step: 'assistant', memoryModel: 'later' })
    expect(restoreProgress()).toEqual({ step: 'assistant', memoryModel: 'later' })
    forgetProgress()
    expect(restoreProgress()).toEqual(start)
  })

  test.each(['', 'assistant', 'nowhere later', 'assistant maybe'])('starts over after %j', (saved) => {
    localStorage.setItem('amai.onboarding', saved)
    expect(restoreProgress()).toEqual(start)
  })
})
