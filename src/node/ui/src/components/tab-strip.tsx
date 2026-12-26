import { ChevronDown } from 'lucide-react'
import { useLayoutEffect, useRef, useState } from 'react'
import { useLocale } from '@/lib/i18n'
import { cn } from '@/lib/utils'
import { Button } from './ui/button'
import { Menu, MenuContent, MenuRadioGroup, MenuRadioItem, MenuTrigger } from './ui/menu'

interface TabStripProps<Value extends string> {
  items: readonly { value: Value; label: string }[]
  value: Value
  onValueChange: (value: Value) => void
  'aria-label': string
  className?: string
}

type Density = 'full' | 'compact' | 'menu'

/**
 * 一排文字标签（记忆的分类、屏幕记录的时间范围）。比分段控件轻：窗口顶部已经有一个分段控件，这里不再叠一个。
 *
 * 放不下时不滚动、不截断：先换成紧凑的间距，还放不下（最小窗口开着检查器、文字较长的语言）就换成一个菜单，
 * 菜单的标题是当前选中的那一项。每一项在任何宽度下都看得到、点得到。
 */
export function TabStrip<Value extends string>({ items, value, onValueChange, className, ...props }: TabStripProps<Value>) {
  const container = useRef<HTMLDivElement>(null)
  const density = useDensity(container, items.map((item) => item.label).join('\n'))
  const strip = (compact: boolean) =>
    items.map((item) => (
      <button
        key={item.value}
        type="button"
        role="radio"
        aria-checked={item.value === value}
        tabIndex={item.value === value ? 0 : -1}
        onClick={() => onValueChange(item.value)}
        className={cn(
          'shrink-0 rounded-full border whitespace-nowrap',
          compact ? 'px-[9px] py-[5px] text-callout' : 'px-3.5 py-1 text-body',
          item.value === value ? 'border-card-border bg-card font-semibold text-foreground' : 'border-transparent text-muted-foreground hover:bg-accent',
        )}
      >
        {item.label}
      </button>
    ))
  return (
    <div ref={container} className={cn('relative min-w-0 flex-1', className)}>
      {/* 量宽度用的两份：按完整与紧凑的间距各排一次，看不见，也不参与布局。 */}
      <div aria-hidden inert className="pointer-events-none invisible absolute top-0 left-0 h-0 overflow-hidden">
        <div data-measure="full" className="flex w-max gap-1">
          {strip(false)}
        </div>
        <div data-measure="compact" className="flex w-max">
          {strip(true)}
        </div>
      </div>
      {density === 'menu' ? (
        <Menu>
          <MenuTrigger asChild>
            <Button variant="ghost" size="medium" className="-ml-2 max-w-full px-2 font-semibold" {...props}>
              <span className="truncate">{items.find((item) => item.value === value)?.label}</span>
              <ChevronDown className="icon-12" aria-hidden />
            </Button>
          </MenuTrigger>
          <MenuContent>
            <MenuRadioGroup value={value} onValueChange={(next) => onValueChange(next as Value)}>
              {items.map((item) => (
                <MenuRadioItem key={item.value} value={item.value}>
                  {item.label}
                </MenuRadioItem>
              ))}
            </MenuRadioGroup>
          </MenuContent>
        </Menu>
      ) : (
        <div
          role="radiogroup"
          tabIndex={-1}
          className={cn('flex items-center', density === 'full' && 'gap-1')}
          // 用鼠标切换不拿走焦点（WebKit 本来如此，Chromium 会拿）：换了范围或分类之后，方向键归下面的内容。
          onMouseDown={(event) => event.preventDefault()}
          onKeyDown={(event) => {
            const step = event.key === 'ArrowRight' ? 1 : event.key === 'ArrowLeft' ? -1 : 0
            const next = items[items.findIndex((item) => item.value === value) + step]
            if (step === 0) return
            // 左右方向键在列表里用来换一条内容：焦点在这一排上时只归它。
            event.stopPropagation()
            event.preventDefault()
            if (!next) return
            onValueChange(next.value)
            const buttons = event.currentTarget.querySelectorAll('button')
            buttons[items.indexOf(next)]?.focus()
          }}
          {...props}
        >
          {strip(density === 'compact')}
        </div>
      )}
    </div>
  )
}

function useDensity(container: React.RefObject<HTMLDivElement | null>, labels: string): Density {
  const [density, setDensity] = useState<Density>('full')
  const locale = useLocale()
  useLayoutEffect(() => {
    const element = container.current
    if (!element) return
    const measure = () => {
      const width = (name: string) => element.querySelector(`[data-measure="${name}"]`)?.scrollWidth ?? 0
      const available = element.clientWidth
      setDensity(width('full') <= available ? 'full' : width('compact') <= available ? 'compact' : 'menu')
    }
    measure()
    const observer = new ResizeObserver(measure)
    observer.observe(element)
    return () => observer.disconnect()
  }, [container, labels, locale])
  return density
}
