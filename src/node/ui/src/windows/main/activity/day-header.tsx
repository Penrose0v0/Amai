/** 页面顶部的日期：星期与"今天 / 昨天"在上，日期在下（点开可以选一天），右侧是前后翻天与回到今天。 */
import { ChevronDown, ChevronLeft, ChevronRight } from 'lucide-react'
import { useState } from 'react'
import { PageBar } from '@/components/layout'
import { Button } from '@/components/ui/button'
import { Spinner, Tooltip } from '@/components/ui/feedback'
import { Popover, PopoverContent, PopoverTrigger } from '@/components/ui/menu'
import { formatMonthDay, formatWeekday, relativeDayName } from '@/lib/format'
import { t } from '@/lib/i18n'
import { useCommandKey } from '@/lib/list-navigation'
import { DayCalendar } from './calendar'
import { dayStart, shiftDay } from './day'

interface DayHeaderProps {
  day: string
  today: string
  isLoading: boolean
  onGo: (day: string) => void
}

export function DayHeader({ day, today, isLoading, onGo }: DayHeaderProps) {
  const [picking, setPicking] = useState(false)
  const date = dayStart(day)
  const goBack = () => onGo(shiftDay(day, -1))
  // 今天之后还没有内容。
  const goForward = () => {
    if (day < today) onGo(shiftDay(day, 1))
  }
  useCommandKey('ArrowLeft', goBack)
  useCommandKey('ArrowRight', goForward)
  useCommandKey('t', () => onGo(today))
  return (
    <PageBar className="items-end pb-2">
      <div className="min-w-0 pl-1">
        <p className="text-sub font-medium text-muted-foreground">{[relativeDayName(date), formatWeekday(date)].filter(Boolean).join(' · ')}</p>
        <h1 className="text-display font-bold">
          <Popover open={picking} onOpenChange={setPicking}>
            <Tooltip content={t('选择日期')}>
              <PopoverTrigger className="flex items-baseline gap-1.5 rounded-control whitespace-nowrap">
                {formatMonthDay(date)}
                <ChevronDown className="icon-14 text-faint-foreground" strokeWidth={2.75} aria-hidden />
              </PopoverTrigger>
            </Tooltip>
            <PopoverContent align="start" aria-label={t('选择日期')} className="w-auto p-3">
              <DayCalendar
                value={day}
                today={today}
                onSelect={(picked) => {
                  setPicking(false)
                  onGo(picked)
                }}
              />
            </PopoverContent>
          </Popover>
        </h1>
      </div>
      <div className="ml-auto flex shrink-0 items-center gap-0.5 pb-0.5">
        {isLoading ? (
          // 本机通常几十毫秒就读完：过一会儿还没有才显示。
          <span role="status" className="mr-1.5 flex animate-appear [animation-delay:200ms] [animation-fill-mode:both]">
            <Spinner aria-label={t('正在读取…')} />
          </span>
        ) : null}
        <Tooltip content={t('前一天')}>
          <Button variant="ghost" size="icon" aria-label={t('前一天')} onClick={goBack}>
            <ChevronLeft className="icon-16" aria-hidden />
          </Button>
        </Tooltip>
        <Tooltip content={t('回到今天')}>
          <Button variant="ghost" size="medium" className="px-2" disabled={day === today} onClick={() => onGo(today)}>
            {t('今天')}
          </Button>
        </Tooltip>
        <Tooltip content={t('后一天')}>
          <Button variant="ghost" size="icon" aria-label={t('后一天')} disabled={day >= today} onClick={goForward}>
            <ChevronRight className="icon-16" aria-hidden />
          </Button>
        </Tooltip>
      </div>
    </PageBar>
  )
}
