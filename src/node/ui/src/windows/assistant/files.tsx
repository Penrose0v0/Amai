/** 随问题发送的文件怎样显示：图片是缩略图，点开放大；其余的是一行名称。 */
import { File as FileIcon, X } from 'lucide-react'
import { type ReactNode, useEffect, useState } from 'react'
import { Button } from '@/components/ui/button'
import { Dialog, DialogClose, DialogContent } from '@/components/ui/dialog'
import type { SentFile } from '@/gen/amai/node/v1/assistant_pb'
import { formatBytes } from '@/lib/format'
import { t } from '@/lib/i18n'
import { sentImageUrl } from '@/lib/images'
import { cn } from '@/lib/utils'
import { type Attachment, isImage } from './attachments'

/** 一张图片，点开放大。取不到时显示 `fallback`。 */
export function Picture({ url, name, className, fallback }: { url: string; name: string; className?: string; fallback: ReactNode }) {
  const [hasFailed, setFailed] = useState(false)
  const [isEnlarged, setEnlarged] = useState(false)
  if (hasFailed) return fallback
  return (
    <>
      <button
        type="button"
        title={name}
        aria-label={t('放大「{0}」', name)}
        className="max-w-full overflow-hidden rounded-compact bg-muted align-bottom ring-1 ring-border"
        onClick={() => setEnlarged(true)}
      >
        <img src={url} alt="" draggable={false} decoding="async" className={cn('max-w-full object-contain', className)} onError={() => setFailed(true)} />
      </button>
      <Dialog open={isEnlarged} onOpenChange={setEnlarged}>
        <DialogContent
          title={<span className="block text-callout wrap-anywhere">{name}</span>}
          className="w-[calc(100vw-48px)]"
          footer={
            <DialogClose asChild>
              <Button size="medium">{t('关闭')}</Button>
            </DialogClose>
          }
        >
          <img src={url} alt={name} draggable={false} className="mx-auto max-w-full" />
        </DialogContent>
      </Dialog>
    </>
  )
}

/** 一问里的文件。`session` 是它所在的对话。 */
export function SentFiles({ session, files }: { session: string; files: readonly SentFile[] }) {
  if (files.length === 0) return null
  return (
    <ul aria-label={t('发送的文件')} className="flex max-w-full flex-wrap items-end justify-end gap-1.5">
      {files.map(({ id, name, type, size }, index) => {
        const chip = <FileChip name={name} size={Number(size)} />
        return (
          <li key={id || index} className="flex max-w-full min-w-0">
            {id && isImage(type) ? <Picture url={sentImageUrl(session, id)} name={name} className="max-h-[140px] min-h-8 min-w-8" fallback={chip} /> : chip}
          </li>
        )
      })}
    </ul>
  )
}

interface DraftFilesProps {
  session: string
  files: readonly Attachment[]
  onRemove: (id: string) => void
}

/** 输入框上面，还没有发出去的。 */
export function DraftFiles({ session, files, onRemove }: DraftFilesProps) {
  if (files.length === 0) return null
  return (
    <ul aria-label={t('要发送的文件')} className="flex max-h-[132px] flex-wrap items-end gap-1.5 overflow-y-auto pt-1 pr-1">
      {files.map((attachment) => {
        const { id, name, size, isImage } = attachment
        return (
          <li key={id} className="group/file relative flex max-w-full min-w-0">
            {isImage ? <Thumbnail session={session} attachment={attachment} /> : <FileChip name={name} size={size} className="pr-6" />}
            <Button
              size="icon-small"
              className="absolute -top-1 -right-1 size-4 bg-popover hover:bg-popover"
              aria-label={t('拿掉「{0}」', name)}
              title={t('拿掉')}
              onClick={() => onRemove(id)}
            >
              <X className="icon-10" strokeWidth={3} aria-hidden />
            </Button>
          </li>
        )
      })}
    </ul>
  )
}

function Thumbnail({ session, attachment: { id, name, size, file } }: { session: string; attachment: Attachment }) {
  const local = useLocalUrl(file)
  const url = file ? local : sentImageUrl(session, id)
  // 网页视图画不出来的格式照样能发送。
  return url ? <Picture url={url} name={name} className="size-12 object-cover" fallback={<FileChip name={name} size={size} className="pr-6" />} /> : <span className="size-12" />
}

/** 还在这台设备上的文件的地址，不再显示时收回。 */
function useLocalUrl(file: File | undefined): string | undefined {
  const [url, setUrl] = useState<string>()
  useEffect(() => {
    if (!file) return
    const made = URL.createObjectURL(file)
    // 用完要收回，所以只能在这里生成，不能在渲染时。
    // eslint-disable-next-line react-hooks/set-state-in-effect
    setUrl(made)
    return () => URL.revokeObjectURL(made)
  }, [file])
  return url
}

function FileChip({ name, size, className }: { name: string; size: number; className?: string }) {
  return (
    <span title={name} className={cn('flex min-w-0 items-center gap-1.5 rounded-compact bg-secondary px-2 py-1.5 text-sub', className)}>
      <FileIcon className="icon-13 text-muted-foreground" aria-hidden />
      <span className="min-w-0 truncate">{name}</span>
      <span className="shrink-0 text-faint-foreground tabular-nums">{formatBytes(size)}</span>
    </span>
  )
}
