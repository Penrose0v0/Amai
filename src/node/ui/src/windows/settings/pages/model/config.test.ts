import { create } from '@bufbuild/protobuf'
import { describe, expect, it } from 'vitest'
import { MemoryModelSettingsSchema, ModelProvider, ModelSource } from '@/gen/amai/v1/settings_pb'
import { isApiKeyOptional, isOnDeviceAddress, sendsDataElsewhere, serviceName, type ModelConfig } from './config'

/** 包括 Hub 的 TestIsOnDeviceURL 里的每一个：两边的结论不同时，这里会说内容留在本机，那边却要发出去。 */
const ON_THIS_DEVICE = ['http://localhost:11434/v1', 'http://LOCALHOST:8080', 'http://127.0.0.1:8080/v1', 'http://127.1.2.3/v1', 'http://[::1]:11434/v1']
const ELSEWHERE = [
  'https://api.openai.com/v1',
  'http://192.168.1.10:11434/v1',
  'http://10.0.0.2/v1',
  'http://my-mac.local:11434/v1',
  'http://localhost.evil.com/v1',
  'http://localhost@evil.com/v1',
  'http://127.1/v1',
  'http://127.0.0.1.evil.com/v1',
  'localhost:11434',
  'not a url',
  '',
]

const openAI = (openaiBaseUrl: string): ModelConfig => create(MemoryModelSettingsSchema, { source: ModelSource.API_KEY, provider: ModelProvider.OPENAI, openaiBaseUrl })

describe('where the content goes', () => {
  it.each(ON_THIS_DEVICE)('%s is on this device', (address) => {
    expect(isOnDeviceAddress(address)).toBe(true)
    expect(isOnDeviceAddress(` ${address} `)).toBe(true)
    expect(sendsDataElsewhere(openAI(address))).toBe(false)
  })

  it.each(ELSEWHERE)('%j is elsewhere', (address) => {
    expect(isOnDeviceAddress(address)).toBe(false)
    expect(sendsDataElsewhere(openAI(address))).toBe(true)
  })

  it('is always elsewhere with an account or with Anthropic', () => {
    for (const source of [ModelSource.CHATGPT_PLAN, ModelSource.CLAUDE_CODE]) expect(sendsDataElsewhere(create(MemoryModelSettingsSchema, { source }))).toBe(true)
    // 之前填过的本机地址属于另一个提供商。
    expect(sendsDataElsewhere({ ...openAI('http://localhost:1/v1'), provider: ModelProvider.ANTHROPIC })).toBe(true)
  })
})

it('names a service at an address of its own by its host, and needs no key for it', () => {
  expect([serviceName(openAI('http://models.example:8080/v1')), isApiKeyOptional(openAI('http://models.example:8080/v1'))]).toEqual(['models.example', true])
  for (const address of ['', 'https://api.openai.com/v1', 'https://API.OPENAI.COM/v1']) expect([serviceName(openAI(address)), isApiKeyOptional(openAI(address))]).toEqual(['OpenAI', false])
})
