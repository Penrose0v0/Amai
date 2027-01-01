import { Code, ConnectError } from '@connectrpc/connect'
import { expect, test } from 'vitest'
import { HUB_UNREACHABLE } from '@/lib/errors'
import { memoryErrorText, originName, protectionReasons } from './labels'

test.each([
  [Code.InvalidArgument, 'memory 7 in the same category already has exactly this text; merge the two instead', '同一分类里已经有一条文字完全相同的记忆。'],
  [Code.InvalidArgument, 'memory text is empty', '文字不能为空。'],
  [Code.InvalidArgument, 'memory 7 was merged into 8', '这条记忆已经被合并进另一条，请修改保留下来的那条。'],
  [Code.InvalidArgument, 'attribute key "x" is too long', '这次修改没有被接受。'],
  [Code.NotFound, 'memory 7 does not exist', '这一条已经不存在，可能刚被删除。'],
  [Code.PermissionDenied, 'not granted', '没有读取这些数据的授权。'],
  [Code.Unavailable, 'store unavailable', 'Amai 的数据文件无法打开。原文件已原样保留，没有被删除或重建。'],
  [Code.Unavailable, HUB_UNREACHABLE, '暂时连不上 Amai Hub，连上之后会自动恢复。'],
  [Code.Internal, 'disk I/O error at /private/path', '出错了，请重试。'],
])('error %i "%s" is explained in words of our own', (code, message, text) => {
  expect(memoryErrorText(new ConnectError(message, code))).toBe(text)
})

test('who wrote a memory; what is not known is shown as it is', () => {
  expect(['user', 'import', 'agent:v3', 'legacy:0.2', 'rule:finance', 'fallback:1', 'sync'].map(originName)).toEqual([
    '你写的',
    '从 Markdown 记忆导入',
    'Amai 整理生成',
    '旧版时间线导入',
    '按规则生成',
    '按规则生成',
    'sync',
  ])
})

test('every reason a memory is protected', () => {
  const at = { $typeName: 'google.protobuf.Timestamp', seconds: 1n, nanos: 0 } as const
  expect(protectionReasons({ origin: 'agent:v3' })).toEqual([])
  expect(protectionReasons({ origin: 'user', userEditedAt: at, confirmTime: at })).toEqual(['你写的', '你改过', '你确认过'])
})
