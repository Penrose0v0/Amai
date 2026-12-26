import { Code, ConnectError } from '@connectrpc/connect'
import { expect, test } from 'vitest'
import { HUB_UNREACHABLE } from '@/lib/errors'
import { failureText } from './failure-text'

test.each([
  ['the hub cannot be reached', new ConnectError(HUB_UNREACHABLE, Code.Unavailable), '连不上 Amai Hub。'],
  ['the hub is there, its model is not', new ConnectError('the model is not available', Code.Unavailable), '助手现在不可用：Amai Hub 上的助手模型没有就绪。'],
  ['another turn is still running', new ConnectError('the previous turn has not finished', Code.FailedPrecondition), '上一条消息还在生成中。'],
  ['no longer paired', new ConnectError('this device is not paired', Code.Unauthenticated), '这台设备与 Amai Hub 的配对已经失效，需要重新配对。'],
  ['nothing arrived for too long', new ConnectError('timeout', Code.DeadlineExceeded), '等待超时，请再试一次。'],
  ['too many questions', new ConnectError('slow down', Code.ResourceExhausted), '请求太频繁，请稍后再试。'],
  ['the answer broke off', new ConnectError('the answer was cut off', Code.DataLoss), '出错了，请重试。'],
  ['a defect', new TypeError('undefined is not a function'), '出错了，请重试。'],
])('%s', (_, error, text) => {
  expect(failureText(error)).toBe(text)
})
