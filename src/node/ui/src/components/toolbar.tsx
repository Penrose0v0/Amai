/** 窗口顶栏上的控件：图标按钮与搜索框。顶栏本身的排版见 windows/main/frame.tsx。 */
import { ChevronDown, Search, X, type LucideIcon } from 'lucide-react'
import { useRef, type ComponentProps, type Ref } from 'react'
import { t } from '@/lib/i18n'
import { isComposing } from '@/lib/platform'
import { cn } from '@/lib/utils'
import { Tooltip } from './ui/feedback'

const control = 'inline-flex h-(--toolbar-control) shrink-0 items-center justify-center border border-card-border bg-card rounded-toolbar'

interface ToolbarButtonProps extends ComponentProps<'button'> {
  icon: LucideIcon
  label: string
  /** 悬停时更完整的说明；缺省与 `label` 相同。 */
  hint?: string
  /** 带一个向下的箭头，作为 MenuTrigger 的内容使用。 */
  menu?: boolean
}

/** 顶栏上的图标按钮。 */
export function ToolbarButton({ icon: Icon, label, hint, menu = false, className, ...props }: ToolbarButtonProps) {
  return (
    <Tooltip content={hint ?? label}>
      <button
        type="button"
        aria-label={label}
        className={cn(control, 'gap-0.5 hover:bg-secondary disabled:opacity-45 data-[state=open]:bg-secondary', menu ? 'px-3' : 'w-(--toolbar-control)', className)}
        {...props}
      >
        <Icon className="icon-16" strokeWidth={1.8} aria-hidden />
        {menu ? <ChevronDown className="icon-12 text-muted-foreground" aria-hidden /> : null}
      </button>
    </Tooltip>
  )
}

interface SearchFieldProps {
  value: string
  onValueChange: (value: string) => void
  /** 按下回车，或清空：立即搜索，不等停顿。 */
  onSubmit: (value: string) => void
  /** 兼作提示与标签。 */
  label: string
  className?: string
  ref?: Ref<HTMLInputElement>
}

export function SearchField({ value, onValueChange, onSubmit, label, className, ref }: SearchFieldProps) {
  const input = useRef<HTMLInputElement>(null)
  const clear = () => {
    onValueChange('')
    onSubmit('')
  }
  return (
    <search className={cn(control, 'min-w-0 shrink justify-start gap-2 px-3 focus-within:outline-3 focus-within:outline-ring', className)}>
      <Search className="icon-14 text-muted-foreground" strokeWidth={2} aria-hidden />
      <input
        ref={(element) => {
          input.current = element
          if (typeof ref === 'function') return ref(element)
          if (ref) ref.current = element
        }}
        type="text"
        role="searchbox"
        enterKeyHint="search"
        autoComplete="off"
        autoCorrect="off"
        spellCheck={false}
        value={value}
        placeholder={label}
        aria-label={label}
        className="min-w-0 flex-1 bg-transparent text-body text-ellipsis focus-visible:outline-none"
        onChange={(event) => onValueChange(event.target.value)}
        onKeyDown={(event) => {
          if (isComposing(event.nativeEvent)) return
          if (event.key === 'Enter') onSubmit(event.currentTarget.value)
          else if (event.key === 'Escape' && value !== '') {
            event.preventDefault()
            clear()
          }
        }}
      />
      {value === '' ? null : (
        <button
          type="button"
          aria-label={t('清除关键词')}
          className="flex size-4 items-center justify-center rounded-full bg-secondary-hover text-muted-foreground hover:text-foreground"
          onClick={() => {
            clear()
            input.current?.focus()
          }}
        >
          <X className="icon-10" strokeWidth={3} aria-hidden />
        </button>
      )}
    </search>
  )
}
