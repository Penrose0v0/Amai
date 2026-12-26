/** 选一天的月历。方向键在日子之间移动，PageUp / PageDown 换月（按住 Shift 换年），Home / End 到这一周的两端，回车选中。 */
import { ChevronLeft, ChevronRight } from 'lucide-react'
import { useEffect, useId, useRef, useState, type KeyboardEvent } from 'react'
import { Button } from '@/components/ui/button'
import { Tooltip } from '@/components/ui/feedback'
import { dayString, formatDate, formatWeekday } from '@/lib/format'
import { locale, t } from '@/lib/i18n'
import { cn } from '@/lib/utils'
import { dayStart, shiftDay } from './day'

interface DayCalendarProps {
  /** 选中的一天（yyyy-MM-dd）。 */
  value: string
  /** 今天。之后的日子还没有内容，不能选。 */
  today: string
  onSelect: (day: string) => void
}

export function DayCalendar({ value, today, onSelect }: DayCalendarProps) {
  // 焦点所在的那一天，也决定显示哪个月。
  const [current, setCurrent] = useState(value > today ? today : value)
  const title = useId()
  const grid = useRef<HTMLTableElement>(null)
  // 打开时、用键盘移动之后，焦点放到那一天上；用按钮换月时焦点留在按钮上。
  const takesFocus = useRef(true)
  useEffect(() => {
    if (!takesFocus.current) return
    takesFocus.current = false
    grid.current?.querySelector<HTMLElement>('[tabindex="0"]')?.focus()
  }, [current])

  const date = dayStart(current)
  const firstWeekday = weekStart()
  const show = (day: string) => setCurrent(day > today ? today : day)
  const onKeyDown = (event: KeyboardEvent) => {
    const column = (date.getDay() - firstWeekday + 7) % 7
    const next = {
      ArrowLeft: () => shiftDay(current, -1),
      ArrowRight: () => shiftDay(current, 1),
      ArrowUp: () => shiftDay(current, -7),
      ArrowDown: () => shiftDay(current, 7),
      Home: () => shiftDay(current, -column),
      End: () => shiftDay(current, 6 - column),
      PageUp: () => shiftMonth(current, event.shiftKey ? -12 : -1),
      PageDown: () => shiftMonth(current, event.shiftKey ? 12 : 1),
    }[event.key]
    if (!next) return
    event.preventDefault()
    takesFocus.current = true
    show(next())
  }

  const weekdays = Array.from({ length: 7 }, (_, index) => dayStart(shiftDay(SUNDAY, firstWeekday + index)))
  const narrow = new Intl.DateTimeFormat(locale(), { weekday: 'narrow' })
  const isLastMonth = current.slice(0, 7) >= today.slice(0, 7)
  return (
    <div className="flex flex-col gap-2">
      <div className="flex items-center gap-0.5">
        <h2 id={title} aria-live="polite" className="mr-auto pl-2 text-headline">
          {new Intl.DateTimeFormat(locale(), { year: 'numeric', month: 'long' }).format(date)}
        </h2>
        <Tooltip content={t('上个月')}>
          <Button variant="ghost" size="icon" aria-label={t('上个月')} onClick={() => show(shiftMonth(current, -1))}>
            <ChevronLeft className="icon-16" aria-hidden />
          </Button>
        </Tooltip>
        <Tooltip content={t('下个月')}>
          <Button variant="ghost" size="icon" aria-label={t('下个月')} disabled={isLastMonth} onClick={() => show(shiftMonth(current, 1))}>
            <ChevronRight className="icon-16" aria-hidden />
          </Button>
        </Tooltip>
      </div>
      <table ref={grid} role="grid" aria-labelledby={title} className="border-separate border-spacing-0.5 tabular-nums" onKeyDown={onKeyDown}>
        <thead>
          <tr>
            {weekdays.map((weekday) => (
              <th key={weekday.getDay()} scope="col" abbr={formatWeekday(weekday)} className="h-6 text-caption font-medium text-faint-foreground">
                {narrow.format(weekday)}
              </th>
            ))}
          </tr>
        </thead>
        <tbody>
          {weeksOf(date, firstWeekday).map((week, row) => (
            <tr key={row}>
              {week.map((day, column) => (
                <td key={column} role="gridcell" aria-selected={day === value} className="size-8 p-0 text-center">
                  {day ? (
                    <button
                      type="button"
                      tabIndex={day === current ? 0 : -1}
                      aria-label={`${formatDate(dayStart(day))} ${formatWeekday(dayStart(day))}`}
                      aria-current={day === today ? 'date' : undefined}
                      disabled={day > today}
                      className={cn(
                        'size-8 rounded-full text-body disabled:text-faint-foreground disabled:opacity-60',
                        day === value ? 'bg-primary font-semibold text-primary-foreground' : 'enabled:hover:bg-accent',
                        day === today && day !== value && 'font-semibold text-link',
                      )}
                      onClick={() => onSelect(day)}
                    >
                      {dayStart(day).getDate()}
                    </button>
                  ) : null}
                </td>
              ))}
            </tr>
          ))}
        </tbody>
      </table>
    </div>
  )
}

/** 任意一个星期日，用来排出星期的名称。 */
const SUNDAY = '2023-01-01'

/** 一周从星期几开始（0 是星期日），按系统的地区；引擎不知道时按星期日。 */
function weekStart(): number {
  const region: Intl.Locale & { getWeekInfo?: () => { firstDay: number }; weekInfo?: { firstDay: number } } = new Intl.Locale(navigator.language)
  return ((region.getWeekInfo?.() ?? region.weekInfo)?.firstDay ?? 7) % 7
}

/** 同一天的前后若干个月；那个月没有这一天时取它的最后一天。 */
function shiftMonth(day: string, months: number): string {
  const date = dayStart(day)
  const last = new Date(date.getFullYear(), date.getMonth() + months + 1, 0)
  return dayString(new Date(last.getFullYear(), last.getMonth(), Math.min(date.getDate(), last.getDate())))
}

/** 一个月排成的几周，不属于这个月的位置为空。总是六周，换月时高度不变。 */
function weeksOf(date: Date, firstWeekday: number): (string | undefined)[][] {
  const [year, month] = [date.getFullYear(), date.getMonth()]
  const offset = (new Date(year, month, 1).getDay() - firstWeekday + 7) % 7
  return Array.from({ length: 6 }, (_, week) =>
    Array.from({ length: 7 }, (_, column) => {
      const day = new Date(year, month, week * 7 + column - offset + 1)
      return day.getMonth() === month ? dayString(day) : undefined
    }),
  )
}
