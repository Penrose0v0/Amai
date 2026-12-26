/**
 * 导出：在系统的选择框里选一个文件夹，写文件，再说明写了什么、哪些没有覆盖。
 * 文件由 Node 写在这台设备上，不会发送到任何地方。
 */
import { useMutation } from '@tanstack/react-query'
import { Code, ConnectError } from '@connectrpc/connect'
import { useEffect, useRef, useState, type ReactNode } from 'react'
import { InlineError } from '@/components/states'
import { Button } from '@/components/ui/button'
import { Dialog, DialogContent } from '@/components/ui/dialog'
import { Spinner } from '@/components/ui/feedback'
import {
  ExportConflictReason,
  ExportService,
  type ExportFolder,
  type ExportJsonResponse,
  type ExportMarkdownResponse,
} from '@/gen/amai/node/v1/export_pb'
import { t } from '@/lib/i18n'
import { platform } from '@/lib/platform'
import { call, rpcMutation } from '@/lib/rpc'
import { memoryErrorText } from './labels'

export type ExportFormat = 'markdown' | 'json'

type Phase =
  /** 系统的选择框开着，页面上没有东西可显示。 */
  | { step: 'choosing' }
  | { step: 'exporting' }
  | { step: 'markdown'; folder: ExportFolder; report: ExportMarkdownResponse }
  | { step: 'json'; folder: ExportFolder; report: ExportJsonResponse }
  | { step: 'failed'; reason: string }

/** 一次只导出一份：正在选文件夹、正在写、结果还开着时，再点一次不做任何事。 */
export function useMemoryExport(): { start: (format: ExportFormat) => void; dialog: ReactNode } {
  const [phase, setPhase] = useState<Phase>()

  const write = async (format: ExportFormat, folder: ExportFolder, replace: string[] = []) => {
    setPhase({ step: 'exporting' })
    try {
      setPhase(
        format === 'markdown'
          ? { step: 'markdown', folder, report: await call(ExportService.method.exportMarkdown, { folderId: folder.id, replace }) }
          : { step: 'json', folder, report: await call(ExportService.method.exportJson, { folderId: folder.id }) },
      )
    } catch (error) {
      setPhase({ step: 'failed', reason: exportErrorText(error) })
    }
  }
  const start = async (format: ExportFormat) => {
    if (phase) return
    setPhase({ step: 'choosing' })
    try {
      const { folder } = await call(ExportService.method.chooseFolder, {})
      if (!folder) setPhase(undefined)
      else if (folder.reserved) setPhase({ step: 'failed', reason: reservedFolder() })
      else await write(format, folder)
    } catch (error) {
      setPhase({ step: 'failed', reason: exportErrorText(error) })
    }
  }

  return {
    start: (format) => void start(format),
    dialog:
      phase && phase.step !== 'choosing' ? (
        <ExportDialog phase={phase} onReplace={(folder, paths) => void write('markdown', folder, paths)} onClose={() => setPhase(undefined)} />
      ) : null,
  }
}

const reservedFolder = () => t('不能导出到 Amai 正在使用的记忆目录，请选择其他文件夹。')

function exportErrorText(error: unknown): string {
  const { code, rawMessage } = ConnectError.from(error)
  // 写文件时的失败都是 internal（src/node/core/src/service/export.rs）。
  if (code === Code.Internal) return t('文件没有写成。请确认文件夹还在、磁盘没有满，并且 Amai 有写入的权限。')
  if (code !== Code.FailedPrecondition) return memoryErrorText(error)
  return rawMessage.includes('automatic export') ? reservedFolder() : t('请重新选择文件夹，再导出一次。')
}

type Result = Exclude<Phase, { step: 'choosing' }>

function ExportDialog({ phase, onReplace, onClose }: { phase: Result; onReplace: (folder: ExportFolder, paths: string[]) => void; onClose: () => void }) {
  const exporting = phase.step === 'exporting'
  const done = useRef<HTMLButtonElement>(null)
  // 写完之后回车就关闭。写的时候按钮不可用，焦点放不上去。
  useEffect(() => {
    if (!exporting) done.current?.focus()
  }, [exporting])
  return (
    <Dialog open onOpenChange={(open) => (open || exporting ? undefined : onClose())}>
      <DialogContent
        title={titleOf(phase)}
        className="w-[520px]"
        locked={exporting}
        onOpenAutoFocus={(event) => event.preventDefault()}
        footer={
          <Button ref={done} size="medium" variant="primary" disabled={exporting} onClick={onClose}>
            {t('完成')}
          </Button>
        }
      >
        <div className="flex flex-col gap-3">
          {exporting ? <Spinner className="icon-18" aria-label={t('正在导出…')} /> : null}
          {phase.step === 'failed' ? <p role="alert">{phase.reason}</p> : null}
          {phase.step === 'json' ? <JsonResult {...phase} /> : null}
          {phase.step === 'markdown' ? <MarkdownResult {...phase} onReplace={(paths) => onReplace(phase.folder, paths)} /> : null}
        </div>
      </DialogContent>
    </Dialog>
  )
}

function titleOf({ step }: Result): string {
  switch (step) {
    case 'exporting':
      return t('正在导出…')
    case 'markdown':
      return t('已导出为 Markdown')
    case 'json':
      return t('已导出为 JSON')
    case 'failed':
      return t('导出没有完成')
  }
}

function JsonResult({ folder, report }: { folder: ExportFolder; report: ExportJsonResponse }) {
  return (
    <>
      <Written folder={folder} report={report} file={report.fileName} />
      <Note>{t('文件里有每一条的隐私等级与来源标识，不含屏幕记录的原文。')}</Note>
    </>
  )
}

function MarkdownResult({ folder, report, onReplace }: { folder: ExportFolder; report: ExportMarkdownResponse; onReplace: (paths: string[]) => void }) {
  const { conflicts, replaced, suppressedBlocks } = report
  // 读不出来的文件没有办法先另存，不能替换。
  const replaceable = conflicts.filter(({ reason }) => reason !== ExportConflictReason.UNREADABLE).map(({ path }) => path)
  const pending = conflicts.find(({ pendingPath }) => pendingPath !== '')?.pendingPath
  return (
    <>
      <Written folder={folder} report={report} />
      <p className="text-callout">{t('新写入或更新 {0} 个文件，{1} 个文件内容没有变化。', report.written, report.unchanged)}</p>
      {replaced.length > 0 ? (
        <div className="flex flex-col gap-1">
          <p className="text-callout">{t('已替换 {0} 个文件，原来的版本另存在：', replaced.length)}</p>
          {replaced.map(({ path, userCopyPath }) => (
            <Path key={path}>{`${path} → ${userCopyPath}`}</Path>
          ))}
        </div>
      ) : null}
      {conflicts.length > 0 ? (
        <div className="flex flex-col items-start gap-2">
          <p className="text-callout font-medium">{t('有 {0} 个文件没有覆盖：', conflicts.length)}</p>
          <ul className="flex flex-col gap-1.5">
            {conflicts.map(({ path, reason }) => (
              <li key={path}>
                <Path>{path}</Path>
                <Note>{conflictReason(reason)}</Note>
              </li>
            ))}
          </ul>
          <Note>
            {t('这次要写的内容放在导出文件夹的 .conflicts 里，可以先比较两个版本。')} {pending ? <Reveal folder={folder} path={pending} /> : null}
          </Note>
          {replaceable.length > 0 ? <Button onClick={() => onReplace(replaceable)}>{t('替换这些文件（先另存原来的版本）')}</Button> : null}
        </div>
      ) : null}
      {suppressedBlocks.length > 0 ? (
        <Note>{t('有 {0} 个文件只写了你的手写内容：其中的区块标记或代码块没有合上，加上 Amai 整理的部分会改变整个文件的读法。', suppressedBlocks.length)}</Note>
      ) : null}
    </>
  )
}

function conflictReason(reason: ExportConflictReason): string {
  switch (reason) {
    case ExportConflictReason.NOT_CREATED_BY_EXPORT:
      return t('那里已经有一个不是由导出生成的同名文件。')
    case ExportConflictReason.UNREADABLE:
      return t('那里的文件读不出来。')
    default:
      return t('上次导出之后，这个文件在别处被修改过。')
  }
}

/** 写了多少内容、写在哪里。`file` 是只写了一个文件时它的名称。 */
function Written({ folder, report, file = '' }: { folder: ExportFolder; report: { memories: number; activities: number; notes: number }; file?: string }) {
  const separator = platform() === 'windows' ? '\\' : '/'
  return (
    <div className="flex flex-col items-start gap-1">
      <p>{t('{0} 条记忆、{1} 条活动、{2} 条笔记', report.memories, report.activities, report.notes)}</p>
      <Path>{file && !folder.path.endsWith(separator) ? `${folder.path}${separator}${file}` : `${folder.path}${file}`}</Path>
      <Reveal folder={folder} path={file} />
    </div>
  )
}

/** 在文件管理器里选中一个文件；`path` 为空时打开文件夹。 */
function Reveal({ folder, path }: { folder: ExportFolder; path: string }) {
  const reveal = useMutation(rpcMutation(ExportService.method.revealExport))
  return (
    <>
      <Button variant="link" size="inline" className="text-caption" onClick={() => reveal.mutate({ folderId: folder.id, path })}>
        {t('在访达中显示')}
      </Button>
      {reveal.error ? <InlineError error={reveal.error} /> : null}
    </>
  )
}

function Path({ children }: { children: string }) {
  return <p className="font-mono text-caption wrap-anywhere select-text">{children}</p>
}

function Note({ children }: { children: ReactNode }) {
  return <div className="text-caption text-muted-foreground">{children}</div>
}
