import { Cloud, Eye, EyeOff, Monitor, Pin, SquarePen, X, type LucideIcon } from 'lucide-react'
import type { ReactNode } from 'react'
import { Button } from '@/components/ui/button'
import { Tooltip } from '@/components/ui/feedback'
import type { PanelFocus, PanelState } from '@/gen/amai/node/v1/assistant_pb'
import type { TurnContextSummary } from '@/gen/amai/v1/assistant_pb'
import { t } from '@/lib/i18n'
import { platform } from '@/lib/platform'
import { cn } from '@/lib/utils'
import type { ModelInUse } from './availability'
import { closePanel, openAssistantSettings } from './panel'

interface HeaderProps {
  panel: PanelState | undefined
  context: TurnContextSummary | undefined
  model: ModelInUse | undefined
  /** 历史对话的按钮。 */
  history: ReactNode
  onNew: () => void
  onPinnedChange: (pinned: boolean) => void
}

/** 面板的上沿：拖动窗口的地方，也说明助手此刻看着什么、用的是哪个模型。 */
export function Header({ panel, context, model, history, onNew, onPinnedChange }: HeaderProps) {
  const pinned = panel?.pinned ?? false
  const focus = panel?.focus
  // 应用被排除时唤出面板就说明没有读取屏幕，不等用户问过之后才说。
  const isBlocked = !focus?.appName && Boolean(context?.blockedReason)
  return (
    <header data-tauri-drag-region="deep" className="flex flex-col gap-2 px-4 pt-3.5 pb-2">
      <div className="flex items-center gap-1.5">
        {history}
        <HeaderButton icon={SquarePen} label={t('新建对话 (⌘N)')} onClick={onNew} />
        <h1 className="ml-0.5 text-title3 font-semibold">Amai</h1>
        <div className="ml-auto flex items-center gap-1.5">
          <HeaderButton
            icon={Pin}
            label={t('固定面板')}
            hint={pinned ? t('已固定：窗口保持打开。点击取消固定，失去焦点时自动关闭。') : t('失去焦点时自动关闭。点击固定（保持打开直到按 ESC 或关闭）。')}
            pressed={pinned}
            className={pinned ? 'text-link [&_svg]:fill-current' : '[&_svg]:rotate-30'}
            onClick={() => onPinnedChange(!pinned)}
          />
          <HeaderButton icon={X} label={t('关闭 (esc)')} onClick={closePanel} />
        </div>
      </div>
      {/* 正在看的窗口可以截短；没有读取屏幕的说明不能，放不下时模型换到下一行。 */}
      <div className={cn('flex min-h-4 items-center gap-x-3 gap-y-1 text-sub', isBlocked && 'flex-wrap justify-between')}>
        {focus?.appName ? <Watching focus={focus} /> : null}
        {isBlocked ? <NotRead /> : null}
        {model ? (
          <Tooltip content={model.explanation}>
            <button
              type="button"
              className={cn(
                'flex min-w-0 shrink-0 items-center gap-1 rounded-control text-caption text-muted-foreground hover:text-foreground',
                isBlocked ? 'max-w-full' : 'ml-auto max-w-[55%]',
              )}
              onClick={openAssistantSettings}
            >
              {model.elsewhere ? <Cloud className="icon-12" aria-hidden /> : <Monitor className="icon-12" aria-hidden />}
              <span className="truncate">{model.label}</span>
            </button>
          </Tooltip>
        ) : null}
      </div>
    </header>
  )
}

interface HeaderButtonProps {
  icon: LucideIcon
  label: string
  /** 比名称更长的说明；没有时提示里就是名称。 */
  hint?: string
  pressed?: boolean
  className?: string
  onClick: () => void
}

function HeaderButton({ icon: Icon, label, hint, pressed, className, onClick }: HeaderButtonProps) {
  return (
    <Tooltip content={hint ?? label}>
      <Button size="icon-small" aria-label={label} aria-pressed={pressed} className={cn('text-muted-foreground hover:text-foreground', className)} onClick={onClick}>
        <Icon className="icon-12" aria-hidden />
      </Button>
    </Tooltip>
  )
}

function Watching({ focus }: { focus: PanelFocus }) {
  const text = watchingText(focus)
  return (
    // Windows 上能拖动窗口的地方收不到鼠标：这一行让出来，截短的标题停一下才看得到全文。
    <p data-tauri-drag-region={platform() === 'windows' ? 'false' : undefined} className="flex min-w-0 items-center gap-1.5 text-muted-foreground" title={text}>
      <Eye className="icon-12" aria-hidden />
      <span className="truncate">{text}</span>
    </p>
  )
}

function NotRead() {
  return (
    <p role="status" className="flex items-start gap-1.5 text-warning">
      <EyeOff className="relative top-0.5 icon-12" aria-hidden />
      {t('当前应用在隐私排除范围内，未读取屏幕')}
    </p>
  )
}

function watchingText({ appName, windowTitle, hasSelection }: PanelFocus): string {
  const watching = windowTitle ? t('正在看 {0} · {1}', appName, windowTitle) : t('正在看 {0}', appName)
  return hasSelection ? watching + t(' · 已选中文字') : watching
}
