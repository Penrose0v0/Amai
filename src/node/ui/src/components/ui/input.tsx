import type { ComponentProps } from 'react'
import { dayString } from '@/lib/format'
import { cn } from '@/lib/utils'

const field =
  'w-full min-w-0 rounded-control border border-input bg-field text-body text-foreground focus-visible:outline-offset-0 disabled:opacity-50 aria-invalid:border-destructive'

export function Input({ className, type = 'text', ...props }: ComponentProps<'input'>) {
  // 名称、地址、密钥都不需要浏览器来纠正或补全；需要时在使用处打开。
  return <input type={type} autoComplete="off" autoCorrect="off" spellCheck={false} className={cn(field, 'h-7 px-2', className)} {...props} />
}

export function Textarea({ className, ...props }: ComponentProps<'textarea'>) {
  return <textarea className={cn(field, 'field-sizing-content min-h-16 resize-none px-2 py-1.5', className)} {...props} />
}

/** 日期与时间，精确到秒。用系统的选择器：两个平台的网页视图都带。 */
export function DateTimeInput({ value, onChange, className, ...props }: Omit<ComponentProps<'input'>, 'value' | 'onChange' | 'type'> & { value: Date; onChange: (value: Date) => void }) {
  return (
    <input
      type="datetime-local"
      step={1}
      // 年份只有四位：Chromium 才会在写完四位之后接着到"时"。
      max="9999-12-31T23:59:59"
      className={cn(field, 'h-7 w-auto px-2 tabular-nums', className)}
      value={localValue(value)}
      onChange={(event) => {
        // 正在输入、还不完整时是空的：保持原来的值，不把它当成 1970 年。
        const next = new Date(event.target.value)
        if (event.target.value && !Number.isNaN(next.getTime())) onChange(next)
      }}
      {...props}
    />
  )
}

/** 本地的年月日与时刻，与 `new Date(…)` 读它时互为逆运算：公元 2 年的时区差不是整分钟，自己换算会差几十秒。 */
function localValue(date: Date): string {
  const [hours, minutes, seconds] = [date.getHours(), date.getMinutes(), date.getSeconds()].map((value) => String(value).padStart(2, '0'))
  // 浏览器自己把整分钟写成不带秒的样子。写法与它一致，React 才不会在每次渲染时都重设一遍、打断正在输入的人。
  return `${dayString(date)}T${hours}:${minutes}${seconds === '00' ? '' : `:${seconds}`}`
}
