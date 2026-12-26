/**
 * 屏幕记录的画面：读取中、图像、或没有图像的原因。
 *
 * 图像交给 `<img>`，由浏览器排队、解码与回收；页面只在看得见的地方放它（见屏幕记录页的虚拟列表），所以同时占用的内存有上限。
 */
import { useQuery } from '@tanstack/react-query'
import { AlignLeft, Clock, EyeOff, TriangleAlert, type LucideIcon } from 'lucide-react'
import { createContext, use, useEffect, useRef, useState, type ReactNode } from 'react'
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

/**
 * 为真时，里面还没有开始取的图像先等着。列表滚得很快时用：那些图像停下来之前就滚过去了，而 WebKit 里已经发出的请求收不回来，
 * 全部取完才轮到正在看的那几张。
 */
export const HoldImages = createContext(false)

interface ObservationImageProps {
  id: string
  /** `IMAGE_HEIGHT` 里的一档。 */
  maxHeight: number
  /** 读屏软件念的说明。旁边已经写着应用与标题时给空字符串。 */
  alt: string
  /** `<img>` 的样式。读取期间先占住位置：外层给出宽高比与底色。 */
  className?: string
  /** 图像外面的框（可以点开、读取时占住位置）。没有图像时不套：`fallback` 是另一种版式。 */
  frame?: (image: ReactNode, loaded: boolean) => ReactNode
  /** 没有图像时显示什么。 */
  fallback: (issue: ImageIssue) => ReactNode
}

export function ObservationImage({ id, maxHeight, fallback, ...props }: ObservationImageProps) {
  useImageEpoch()
  const url = observationImageUrl(id, maxHeight)
  // 换了一张就重新开始：上一张的失败不能算到这一张头上。
  return <LoadingImage key={url} id={id} url={url} maxHeight={maxHeight} fallback={fallback} {...props} />
}

function LoadingImage({ id, url, maxHeight, alt, className, frame, fallback }: ObservationImageProps & { url: string }) {
  const hold = use(HoldImages)
  const [started, setStarted] = useState(!hold)
  if (!hold && !started) setStarted(true)
  const [state, setState] = useState<'loading' | 'loaded' | 'failed'>('loading')
  const image = useRef<HTMLImageElement>(null)
  useEffect(() => {
    const element = image.current
    return () => {
      // 滚过去了就不必再取：Chromium 会撤回请求（WebKit 不会）。所在的页面只是暂时隐藏时元素还在，保留。
      if (element && !element.isConnected) element.removeAttribute('src')
    }
  }, [])
  if (state === 'failed') return <MissingImage id={id} url={url} maxHeight={maxHeight} fallback={fallback} onAvailable={() => setState('loading')} />
  const loaded = state === 'loaded'
  const picture = (
    <img
      ref={image}
      src={started ? url : undefined}
      alt={alt}
      draggable={false}
      decoding="async"
      className={cn('transition-opacity duration-100', !loaded && 'opacity-0', className)}
      onLoad={() => setState('loaded')}
      onError={() => setState('failed')}
    />
  )
  return frame ? frame(picture, loaded) : picture
}

type MissingImageProps = Pick<ObservationImageProps, 'id' | 'maxHeight' | 'fallback'> & { url: string; onAvailable: () => void }

function MissingImage({ id, url, maxHeight, fallback, onAvailable }: MissingImageProps) {
  const { data, isError } = useQuery({
    queryKey: ['observation-image-issue', id, url],
    queryFn: async ({ signal }) => {
      const issue = await imageIssue(id, maxHeight, signal)
      // 当作没有读到：重新连上 Hub 之后，失败的查询会再读一次（changes.ts）。
      if (issue === 'unavailable') throw new Error('the image is not available at the moment')
      return issue
    },
  })
  // 之前取不到、现在取得到了才重新显示。一开始就取得到却画不出来的（浏览器不认识的格式）不反复试。
  const wasUnavailable = useRef(false)
  useEffect(() => {
    if (isError) wasUnavailable.current = true
    else if (data === 'stored' && wasUnavailable.current) onAvailable()
  }, [data, isError, onAvailable])
  if (isError || data === 'stored') return fallback('unavailable')
  return data ? fallback(data) : null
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

/** 旁边另有内容时的一行小字。 */
export function ImageIssueLabel({ issue, className }: { issue: ImageIssue; className?: string }) {
  const { icon: Icon, label } = ISSUES[issue]
  return (
    <span className={cn('flex items-center gap-1 text-caption text-faint-foreground', className)}>
      <Icon className="icon-12" aria-hidden />
      <span className="truncate">{label()}</span>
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

/** 详情里的大图：点开放大。没有图像时只有一行说明，不留一个空框。排成一格一格的小图时，放大用更高的一档（`enlargedHeight`）才看得清文字。 */
export function Screenshot({ id, maxHeight, enlargedHeight = maxHeight, alt }: { id: string; maxHeight: number; enlargedHeight?: number; alt: string }) {
  const [enlarged, setEnlarged] = useState(false)
  return (
    <>
      <ObservationImage
        id={id}
        maxHeight={maxHeight}
        alt={alt}
        className="w-full"
        frame={(image, loaded) => (
          <button
            type="button"
            disabled={!loaded}
            {...(loaded ? { title: t('点击放大'), 'aria-label': t('点击放大') } : {})}
            className={cn('block w-full overflow-hidden rounded-control', loaded ? 'ring-1 ring-border' : 'aspect-16/10 bg-muted')}
            onClick={() => setEnlarged(true)}
          >
            {image}
          </button>
        )}
        fallback={(issue) => <ImageIssueMessage issue={issue} />}
      />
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
