/**
 * 屏幕记录的画面：读取中、图像、或没有图像的原因。
 *
 * 图像交给 `<img>`，由浏览器排队、解码与回收；页面只在看得见的地方放它（见屏幕记录页的虚拟列表），所以同时占用的内存有上限。
 */
import { useQuery } from '@tanstack/react-query'
import { AlignLeft, Clock, EyeOff, TriangleAlert, type LucideIcon } from 'lucide-react'
import { useState, type ReactNode } from 'react'
import { t } from '@/lib/i18n'
import { imageIssue, observationImageUrl, useImageEpoch, type ImageIssue } from '@/lib/images'
import { cn } from '@/lib/utils'
import { Button } from './ui/button'
import { Dialog, DialogClose, DialogContent } from './ui/dialog'

const ISSUES: Record<ImageIssue, { icon: LucideIcon; label: () => string; message: () => string }> = {
  none: { icon: AlignLeft, label: () => t('未保存截图'), message: () => t('这一条没有保存截图。') },
  withheld: { icon: EyeOff, label: () => t('截图未保存'), message: () => t('这张截图没能完成脱敏，所以没有保存。') },
  expired: { icon: Clock, label: () => t('截图已过期'), message: () => t('截图已超过保留期限，已删除。') },
  unreadable: { icon: TriangleAlert, label: () => t('截图已损坏'), message: () => t('截图文件损坏，无法显示。') },
  unavailable: { icon: TriangleAlert, label: () => t('无法显示截图'), message: () => t('无法显示截图。') },
}

interface ObservationImageProps {
  id: string
  /** `IMAGE_HEIGHT` 里的一档。 */
  maxHeight: number
  /** 读屏软件念的说明。旁边已经写着应用与标题时给空字符串。 */
  alt: string
  /** `<img>` 的样式。读取期间先占住位置：外层给出宽高比与底色。 */
  className?: string
  /** 没有图像时显示什么。 */
  fallback: (issue: ImageIssue) => ReactNode
  onLoad?: () => void
}

export function ObservationImage({ id, maxHeight, fallback, ...props }: ObservationImageProps) {
  useImageEpoch()
  const url = observationImageUrl(id, maxHeight)
  // 换了一张就重新开始：上一张的失败不能算到这一张头上。
  return <LoadingImage key={url} id={id} url={url} maxHeight={maxHeight} fallback={fallback} {...props} />
}

function LoadingImage({ id, url, maxHeight, alt, className, fallback, onLoad }: ObservationImageProps & { url: string }) {
  const [state, setState] = useState<'loading' | 'loaded' | 'failed'>('loading')
  const issue = useQuery({
    queryKey: ['observation-image-issue', url],
    queryFn: ({ signal }) => imageIssue(id, maxHeight, signal),
    enabled: state === 'failed',
  })
  if (state === 'failed') return issue.data ? fallback(issue.data) : null
  return (
    <img
      src={url}
      alt={alt}
      draggable={false}
      decoding="async"
      className={cn('transition-opacity duration-100', state === 'loading' && 'opacity-0', className)}
      onLoad={() => {
        setState('loaded')
        onLoad?.()
      }}
      onError={() => setState('failed')}
    />
  )
}

/** 缩略图的位置上：图标加一句短的。 */
export function ImageIssueTile({ issue }: { issue: ImageIssue }) {
  const { icon: Icon, label } = ISSUES[issue]
  return (
    <span className="flex size-full flex-col items-center justify-center gap-1 text-sub text-muted-foreground">
      <Icon className="icon-14" aria-hidden />
      {label()}
    </span>
  )
}

/** 详情里的完整说明。 */
export function ImageIssueMessage({ issue }: { issue: ImageIssue }) {
  const { icon: Icon, message } = ISSUES[issue]
  return (
    <p className="flex items-start gap-1.5 text-callout text-muted-foreground">
      <Icon className="relative top-[1.5px] icon-13" aria-hidden />
      {message()}
    </p>
  )
}

/** 详情里的大图：点开放大。排成一格一格的小图时，放大用更高的一档（`enlargedHeight`）才看得清文字。 */
export function Screenshot({ id, maxHeight, enlargedHeight = maxHeight, alt }: { id: string; maxHeight: number; enlargedHeight?: number; alt: string }) {
  const [state, setState] = useState<{ id: string; status: 'loading' | 'loaded' | 'failed' }>({ id, status: 'loading' })
  const [enlarged, setEnlarged] = useState(false)
  const status = state.id === id ? state.status : 'loading'
  return (
    <>
      <button
        type="button"
        disabled={status !== 'loaded'}
        title={status === 'loaded' ? t('点击放大') : undefined}
        aria-label={status === 'loaded' ? t('点击放大') : undefined}
        className={cn('block w-full overflow-hidden rounded-control text-left', status === 'loading' && 'aspect-16/10 bg-muted', status === 'loaded' && 'ring-1 ring-border')}
        onClick={() => setEnlarged(true)}
      >
        <ObservationImage
          id={id}
          maxHeight={maxHeight}
          alt={alt}
          className="w-full"
          onLoad={() => setState({ id, status: 'loaded' })}
          fallback={(issue) => <ImageIssueMessage issue={issue} />}
        />
      </button>
      <Dialog open={enlarged} onOpenChange={setEnlarged}>
        <DialogContent
          title={<span className="sr-only">{alt}</span>}
          className="h-[calc(100vh-48px)] w-[calc(100vw-48px)]"
          footer={
            <DialogClose asChild>
              <Button size="medium">{t('关闭')}</Button>
            </DialogClose>
          }
        >
          <ObservationImage id={id} maxHeight={enlargedHeight} alt={alt} className="size-full object-contain" fallback={(issue) => <ImageIssueMessage issue={issue} />} />
        </DialogContent>
      </Dialog>
    </>
  )
}
