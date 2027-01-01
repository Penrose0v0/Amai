/** 随问题发送的文件：从哪里来、能不能加、怎样交给 Node。发出之前只有界面拿着它们，拿掉一个不用告诉谁。 */
import { useEffect, useEffectEvent, useState } from 'react'
import type { AgentProblem } from '@/gen/amai/node/v1/agent_pb'
import { AssistantService, type SentFile } from '@/gen/amai/node/v1/assistant_pb'
import { formatBytes } from '@/lib/format'
import { t } from '@/lib/i18n'
import { call } from '@/lib/rpc'

/** Agent 一个问题收这么多个；一个与全部各有多大的上限，Node 也守着（按 1024 算，稍宽一点）。 */
const MAX_COUNT = 20
const MAX_SIZE = 100_000_000
const MAX_TOTAL = 200_000_000
/** 一次调用最多 4 MiB。 */
const PIECE = 1 << 20

export interface Attachment {
  id: string
  name: string
  size: number
  isImage: boolean
  /** 还在这台设备上的。没有时是最后一问里原来就有的，由 Agent 保存着。 */
  file?: File
}

/** 还没有发出去的一句。 */
export interface Draft {
  text: string
  files: readonly Attachment[]
}

export const EMPTY: Draft = { text: '', files: [] }

export const isEmpty = ({ text, files }: Draft) => text.trim() === '' && files.length === 0

/** 没有发出去的还给输入框：这期间写下的留在它后面。 */
export function inFrontOf(written: Draft, returned: Draft): Draft {
  return { text: [returned.text, written.text].filter((text) => text !== '').join('\n'), files: [...returned.files, ...written.files] }
}

let count = 0
/** 页面重新加载之后也不与以前的重复。 */
const newId = () => `${Date.now()}-${++count}`

export const isImage = (type: string) => type.startsWith('image/')

export const attachSent = ({ id, name, type, size }: SentFile): Attachment => ({ id, name, size: Number(size), isImage: isImage(type) })

/** 加上几个文件。加不了的说明原因，其余的照样加上。 */
export function attach(present: readonly Attachment[], added: readonly File[]): { files: readonly Attachment[]; refusal?: string } {
  const files = [...present]
  let refusal: string | undefined
  for (const file of added) {
    const total = files.reduce((sum, { size }) => sum + size, file.size)
    if (files.length >= MAX_COUNT) refusal = t('一次最多发送 {0} 个文件。', MAX_COUNT)
    else if (file.size > MAX_SIZE) refusal = t('「{0}」太大了：一个文件最大 {1}。', file.name, formatBytes(MAX_SIZE))
    else if (total > MAX_TOTAL) refusal = t('这些文件加起来太大了：一次最多 {0}。', formatBytes(MAX_TOTAL))
    else files.push({ id: newId(), name: file.name, size: file.size, isImage: isImage(file.type), file })
  }
  return refusal === undefined ? { files } : { files, refusal }
}

/**
 * 粘贴进来的文件；粘贴的是文字时没有。
 *
 * 从表格、文档里拷贝的文字常常还带着一张它的图：同时有带格式的文字时要的是文字。在访达里拷贝的文件也有文字（它的名称），但没有格式。
 */
export function pastedFiles({ files, types }: Pick<DataTransfer, 'files' | 'types'>): File[] {
  return types.includes('text/plain') && types.includes('text/html') ? [] : [...files]
}

/** 拖进来的文件。文件夹不能发送。 */
function droppedFiles({ items, files }: DataTransfer): { files: File[]; hasFolder: boolean } {
  const isFolder = [...items].filter(({ kind }) => kind === 'file').map((item) => item.webkitGetAsEntry()?.isDirectory ?? false)
  return { files: [...files].filter((_, index) => !isFolder[index]), hasFolder: isFolder.includes(true) }
}

/** 拖到窗口里任何地方都可以。返回正拖着文件停在窗口上没有。没有 `onDrop` 时不接，也不让网页视图自己去打开它。 */
export function useFileDrop(onDrop: ((files: File[], refusal?: string) => void) | undefined): boolean {
  const [isOver, setOver] = useState(false)
  const accepts = onDrop !== undefined
  const drop = useEffectEvent((data: DataTransfer) => {
    const { files, hasFolder } = droppedFiles(data)
    onDrop?.(files, hasFolder ? t('不能发送文件夹，请选择里面的文件。') : undefined)
  })
  useEffect(() => {
    // 从一个元素移到另一个时也有离开的事件：过一小会儿没有再经过才算走了。
    let leaving: ReturnType<typeof setTimeout> | undefined
    const over = (event: DragEvent) => {
      if (!event.dataTransfer?.types.includes('Files')) return
      event.preventDefault()
      event.dataTransfer.dropEffect = accepts ? 'copy' : 'none'
      clearTimeout(leaving)
      setOver(accepts)
    }
    const leave = () => {
      clearTimeout(leaving)
      leaving = setTimeout(() => setOver(false), 100)
    }
    const end = (event: DragEvent) => {
      if (!event.dataTransfer?.types.includes('Files')) return
      event.preventDefault()
      clearTimeout(leaving)
      setOver(false)
      if (accepts) drop(event.dataTransfer)
    }
    document.addEventListener('dragover', over)
    document.addEventListener('dragleave', leave)
    document.addEventListener('drop', end)
    return () => {
      clearTimeout(leaving)
      document.removeEventListener('dragover', over)
      document.removeEventListener('dragleave', leave)
      document.removeEventListener('drop', end)
    }
  }, [accepts])
  return isOver
}

/** 把还在这台设备上的交给 Node，返回全部文件的编号，接着就可以提问。中止之后不再往下交。 */
export async function handOver(files: readonly Attachment[], signal: AbortSignal): Promise<{ ids: string[]; problem?: AgentProblem | undefined }> {
  const ids: string[] = []
  let first = true
  for (const { id, name, file } of files) {
    ids.push(id)
    if (!file) continue
    for (let at = 0; (at === 0 || at < file.size) && !signal.aborted; at += PIECE) {
      const data = new Uint8Array(await file.slice(at, at + PIECE).arrayBuffer())
      const { problem } = await call(AssistantService.method.prepareFile, { id, name, data, first })
      if (problem) return { ids, problem }
      first = false
    }
  }
  return { ids }
}
