import { Cloud, Eye, EyeOff, Monitor, Pin, SquarePen, X, type LucideIcon } from 'lucide-react'
import type { ReactNode } from 'react'
import { Button } from '@/components/ui/button'
import { Tooltip } from '@/components/ui/feedback'
import type { PanelFocus, PanelState } from '@/gen/amai/node/v1/assistant_pb'
import type { TurnContextSummary } from '@/gen/amai/v1/assistant_pb'
import { t } from '@/lib/i18n'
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
      <div className="flex min-h-4 items-center gap-3 text-sub">
        <Watching focus={panel?.focus} context={context} />
        {model ? (
          <Tooltip content={model.explanation}>
            <button
              type="button"
              className="ml-auto flex max-w-[55%] min-w-0 shrink-0 items-center gap-1 rounded-control text-caption text-muted-foreground hover:text-foreground"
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

/** 助手看得到什么。应用被排除时唤出面板就说明没有读取屏幕，不等用户问过之后才说。 */
function Watching({ focus, context }: { focus: PanelFocus | undefined; context: TurnContextSummary | undefined }) {
  if (focus?.appName) {
    const text = watchingText(focus)
    return (
      <p className="flex min-w-0 items-center gap-1.5 text-muted-foreground" title={text}>
        <Eye className="icon-12" aria-hidden />
        <span className="truncate">{text}</span>
      </p>
    )
  }
  if (!context?.blockedReason) return null
  return (
    <p role="status" className="flex min-w-0 items-center gap-1.5 text-warning" title={t('当前应用在隐私排除范围内，未读取屏幕')}>
      <EyeOff className="icon-12" aria-hidden />
      <span className="truncate">{t('当前应用在隐私排除范围内，未读取屏幕')}</span>
    </p>
  )
}

function watchingText({ appName, windowTitle, hasSelection }: PanelFocus): string {
  const watching = windowTitle ? t('正在看 {0} · {1}', appName, windowTitle) : t('正在看 {0}', appName)
  return hasSelection ? watching + t(' · 已选中文字') : watching
}
