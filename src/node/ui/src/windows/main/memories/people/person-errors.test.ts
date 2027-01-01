import { Code, ConnectError } from '@connectrpc/connect'
import { expect, test } from 'vitest'
import { personErrorText } from './person-errors'

// 左边是 Hub 的说法（src/hub/internal/store/person.go）：它们改了，这里也要跟着改。
test.each([
  ['person name is empty', '名称不能为空。'],
  ['person name is too long', '名称或别名太长了，请控制在 120 个字以内。'],
  ['an alias is too long', '名称或别名太长了，请控制在 120 个字以内。'],
  ['too many aliases', '别名太多了，最多 20 个。'],
  ['a person attribute is too long', '有一项信息太长了，请控制在 400 个字以内。'],
  ['too many person attributes', '信息的项数太多了，最多 20 项。'],
  ['person 6f1c was merged into 90ab', '这份档案已经并入另一份，请修改保留下来的那份。'],
  ['something new', '这次修改没有被接受。'],
])('a write refused because "%s"', (reason, text) => {
  expect(personErrorText(new ConnectError(`invalid write: ${reason}`, Code.InvalidArgument))).toBe(text)
})

test('any other failure is explained without the message of the Hub', () => {
  expect(personErrorText(new ConnectError('person 6f1c was merged into 90ab', Code.FailedPrecondition))).toBe('这份档案已经并入另一份，请修改保留下来的那份。')
  expect(personErrorText(new ConnectError('person 6f1c not found', Code.NotFound))).toBe('这一条已经不存在，可能刚被删除。')
  expect(personErrorText(new ConnectError('person name is empty: 陈晓', Code.Internal))).toBe('出错了，请重试。')
})
