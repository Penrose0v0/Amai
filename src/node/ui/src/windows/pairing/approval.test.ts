import { create } from '@bufbuild/protobuf'
import { describe, expect, it } from 'vitest'
import { PairingRequestSchema, PairingState } from '@/gen/amai/v1/pairing_pb'
import { follow, type Approval } from './approval'

const { PENDING, APPROVED, COMPLETED, DENIED, EXPIRED, FAILED } = PairingState
const request = (requestId: string, state = PENDING) => create(PairingRequestSchema, { requestId, state, deviceName: `device ${requestId}` })
const nothing = new Set<string>()
const asking = (id: string): Approval => ({ step: 'asking', request: request(id) })
const showing = (id: string): Approval => ({ step: 'code', request: request(id), code: 'K7QM-3XPD', validUntil: new Date(0) })

describe('which pairing request to ask about', () => {
  it('asks about a pending request that was not answered', () => {
    expect(follow(undefined, [], nothing)).toBeUndefined()
    expect(follow(undefined, [request('a', DENIED), request('b', APPROVED)], nothing)).toBeUndefined()
    expect(follow(undefined, [request('a')], nothing)).toMatchObject({ step: 'asking', request: { requestId: 'a' } })
    expect(follow(undefined, [request('a')], new Set(['a']))).toBeUndefined()
  })

  it('takes the latest of several, but never swaps the one that is shown', () => {
    const both = [request('a'), request('b')]
    expect(follow(undefined, both, nothing)?.request.requestId).toBe('b')
    const current = asking('a')
    expect(follow(current, both, nothing)).toBe(current)
  })

  it.each([APPROVED, DENIED, EXPIRED, FAILED, COMPLETED])('moves on when the request ends in state %i without an answer here', (state) => {
    expect(follow(asking('a'), [request('a', state)], nothing)).toBeUndefined()
    expect(follow(asking('a'), [request('b'), request('a', state)], nothing)?.request.requestId).toBe('b')
  })

  it('moves on when the hub has forgotten the request', () => {
    expect(follow(asking('a'), [], nothing)).toBeUndefined()
  })
})

describe('after the code is shown', () => {
  it('keeps showing the code while the new device can still use it', () => {
    const current = showing('a')
    // 确认之前发出的那次读取晚到，状态还是等待确认。
    for (const state of [PENDING, APPROVED]) expect(follow(current, [request('a', state), request('b')], nothing)).toBe(current)
  })

  it.each([
    [COMPLETED, { step: 'finished' }],
    [FAILED, { step: 'failed', failure: 'too-many-wrong-codes' }],
    [EXPIRED, { step: 'failed', failure: 'code-expired' }],
    [DENIED, { step: 'failed', failure: 'code-expired' }],
  ])('tells how it ended (state %i)', (state, result) => {
    expect(follow(showing('a'), [request('a', state)], nothing)).toMatchObject({ ...result, request: { requestId: 'a' } })
  })

  it('leaves the result up until the user has seen it', () => {
    expect(follow(showing('a'), [], nothing)).toMatchObject({ step: 'failed', failure: 'code-expired' })
    const finished: Approval = { step: 'finished', request: request('a') }
    expect(follow(finished, [request('b')], nothing)).toBe(finished)
    expect(follow(finished, [], nothing)).toBe(finished)
  })
})
