import { expect, test } from 'vitest'
import { attach, inFrontOf, pastedFiles } from './attachments'

const file = (name: string, size = 1, type = 'text/plain') => {
  const made = new File(['x'], name, { type })
  Object.defineProperty(made, 'size', { value: size })
  return made
}
const names = ({ files }: ReturnType<typeof attach>) => files.map(({ name }) => name)
const MB = 1 << 20

test('what is too large is refused by name; the rest is still added', () => {
  const result = attach([], [file('a.txt'), file('video.mov', 101 * MB), file('b.png', 1, 'image/png')])
  expect(names(result)).toEqual(['a.txt', 'b.png'])
  expect(result.files.map(({ isImage }) => isImage)).toEqual([false, true])
  expect(result.refusal).toBe('「video.mov」太大了：一个文件最大 100 MB。')
})

test('everything together has a limit too, and so has the number', () => {
  const two = attach([], [file('1', 90 * MB), file('2', 90 * MB)])
  expect(two.refusal).toBeUndefined()
  const three = attach(two.files, [file('3', 90 * MB), file('4')])
  expect(names(three)).toEqual(['1', '2', '4'])
  expect(three.refusal).toBe('这些文件加起来太大了：一次最多 200 MB。')

  const many = attach([], Array.from({ length: 21 }, (_, index) => file(`${index}`)))
  expect(many.files).toHaveLength(20)
  expect(many.refusal).toBe('一次最多发送 20 个文件。')
  expect(new Set(many.files.map(({ id }) => id)).size).toBe(20)
})

test('text copied from a document is text, although it brings a picture of itself', () => {
  const picture = file('image.png', 1, 'image/png')
  const paste = (...types: string[]) => pastedFiles({ files: [picture] as unknown as FileList, types })
  expect(paste('text/plain', 'text/html', 'image/png')).toEqual([])
  // 网页里拷贝的图片带着它的 `<img>`；访达里拷贝的文件带着名称。
  expect(paste('text/html', 'image/png')).toEqual([picture])
  expect(paste('text/plain', 'Files')).toEqual([picture])
  expect(paste('Files')).toEqual([picture])
})

test('what was not sent comes back in front of what was written meanwhile', () => {
  const [one, two] = attach([], [file('1'), file('2')]).files
  expect(inFrontOf({ text: '后写的', files: [two!] }, { text: '没发出去', files: [one!] })).toEqual({ text: '没发出去\n后写的', files: [one, two] })
  expect(inFrontOf({ text: '', files: [] }, { text: '没发出去', files: [] }).text).toBe('没发出去')
})
