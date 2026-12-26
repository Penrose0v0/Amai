/** 几处共用的内容写法：等级、应用、图像。 */
import { Code, ConnectError, createRouterTransport } from '@connectrpc/connect'
import { renderHook, waitFor } from '@testing-library/react'
import { describe, expect, test, vi } from 'vitest'
import { NodeService } from '@/gen/amai/node/v1/node_pb'
import { PrivacyLevel } from '@/gen/amai/v1/common_pb'
import { fallbackAppName, useApps } from './apps'
import { setBackend } from './backend'
import { forgetImages, imageIssue, observationImageUrl } from './images'
import { categoryName, MEMORY_TOPICS } from './memory-categories'
import { ASSIGNABLE_LEVELS, classifyingModel, GRANTABLE_LEVELS, privacyBasisName, privacyLevelAudience, privacyLevelName } from './privacy'

const { L0, L1, L2, L3, L4, UNSPECIFIED } = PrivacyLevel

describe('privacy levels', () => {
  test('every level has a name and says who can read it', () => {
    const levels = [...ASSIGNABLE_LEVELS, UNSPECIFIED]
    expect(levels.map(privacyLevelName)).toEqual(['L0 低', 'L1 中', 'L2 高', 'L3 极高', 'L4 受保护', '未分类'])
    expect(new Set(levels.map(privacyLevelAudience)).size).toBe(6)
    expect(GRANTABLE_LEVELS).toEqual([L0, L1, L2])
  })

  test('a level this version does not know is shown by number', () => {
    expect(privacyLevelName(6 as PrivacyLevel)).toBe('L5')
    expect(privacyLevelAudience(6 as PrivacyLevel)).toBe('不会开放给助手或任何外部 Agent。')
  })

  test('the origin of a level', () => {
    expect(privacyBasisName('user', L2)).toBe('用户设定')
    expect(privacyBasisName('inherited', UNSPECIFIED)).toBe('继承自来源')
    expect(privacyBasisName('rule:secret', L4)).toBe('预设规则')
    expect(privacyBasisName('rule:migration', L1)).toBe('迁移时的初值')
    expect(privacyBasisName('auto:l4-2', L4)).toBe('本地检测')
    expect(privacyBasisName('auto:llm:some-model', L1)).toBe('由模型分类')
    expect(privacyBasisName('auto:llm:some-model', UNSPECIFIED)).toBe('模型未能判断')
    expect(privacyBasisName('auto:rules-3', L3)).toBe('本地规则')
    // 刚保存、还没有分类：不标注。
    expect(privacyBasisName('auto:none', UNSPECIFIED)).toBeUndefined()
    expect(classifyingModel('auto:llm:some-model')).toBe('some-model')
    expect(classifyingModel('user')).toBeUndefined()
  })
})

test('memory topics have distinct names', () => {
  expect(new Set(MEMORY_TOPICS.map(categoryName)).size).toBe(MEMORY_TOPICS.length)
})

describe('apps', () => {
  const connect = (getAppInfo: (ids: string[]) => { appId: string; name: string }[]) =>
    setBackend({
      imageUrl: String,
      imageFailure: () => Promise.resolve(null),
      transport: createRouterTransport(({ service }) => service(NodeService, { getAppInfo: ({ appIds }) => ({ apps: getAppInfo(appIds) }) })),
    })

  test('names are taken from the identifier until the Node answers', () => {
    expect(fallbackAppName('com.apple.dt.Xcode')).toBe('Xcode')
    expect(fallbackAppName('com.figma.Desktop')).toBe('Figma')
    expect(fallbackAppName('com.tinyspeck.slackmacgap')).toBe('Slackmacgap')
    expect(fallbackAppName('Visual Studio Code')).toBe('Visual Studio Code')
    expect(fallbackAppName('notepad.exe')).toBe('Notepad')
    expect(fallbackAppName('Terminal')).toBe('Terminal')
  })

  test('are looked up in one call for everything on screen', async () => {
    const lookup = vi.fn((ids: string[]) => ids.filter((id) => id !== 'com.example.gone').map((id) => ({ appId: id, name: `App ${id}` })))
    connect(lookup)
    const first = renderHook(() => useApps(['com.example.one', 'com.example.gone']))
    const second = renderHook(() => useApps(['com.example.one', 'com.example.two']))
    expect(first.result.current.map((app) => app.name)).toEqual(['One', 'Gone'])
    await waitFor(() => expect(second.result.current[1]?.name).toBe('App com.example.two'))
    expect(first.result.current.map((app) => app.name)).toEqual(['App com.example.one', 'Gone'])
    expect(lookup).toHaveBeenCalledTimes(1)
    expect(lookup.mock.calls[0]?.[0]).toEqual(['com.example.one', 'com.example.gone', 'com.example.two'])
  })

  test('are looked up again after a failure', async () => {
    let calls = 0
    connect((ids) => {
      calls += 1
      if (calls === 1) throw new ConnectError('starting', Code.Unavailable)
      return ids.map((id) => ({ appId: id, name: 'Found' }))
    })
    const failed = renderHook(() => useApps(['com.example.editor']))
    await waitFor(() => expect(calls).toBe(1))
    await new Promise((resolve) => setTimeout(resolve, 10))
    expect(failed.result.current[0]?.name).toBe('Editor')
    failed.unmount()

    const { result } = renderHook(() => useApps(['com.example.editor']))
    await waitFor(() => expect(result.current[0]?.name).toBe('Found'))
    expect(calls).toBe(2)
  })
})

describe('images', () => {
  const connect = (reason: string | null) =>
    setBackend({ imageUrl: (target) => `image/${target}`, imageFailure: () => Promise.resolve(reason), transport: createRouterTransport(() => undefined) })

  test('change address when something was deleted', () => {
    connect(null)
    const before = observationImageUrl('obs-1', 360)
    expect(before).toContain('image/obs-1?max_height=360')
    forgetImages()
    expect(observationImageUrl('obs-1', 360)).not.toBe(before)
  })

  test('explain why there is none, without guessing', async () => {
    const reasons = { stored: 'stored', none: 'none', withheld: 'withheld', expired: 'expired', unreadable: 'unreadable', fileMissing: 'expired', somethingNew: 'unavailable' }
    for (const [reason, issue] of Object.entries(reasons)) {
      connect(reason)
      expect(await imageIssue('obs', 360, new AbortController().signal)).toBe(issue)
    }
    connect(null)
    expect(await imageIssue('obs', 360, new AbortController().signal)).toBe('unavailable')
  })
})
