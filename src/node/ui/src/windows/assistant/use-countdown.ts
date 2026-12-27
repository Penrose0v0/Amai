import { useEffect, useState } from 'react'

const SECOND = 1000

/** 离 `until` 还有多久，例如 1:59；到了之后停在 0:00。 */
export function useCountdown(until: Date | undefined): string {
  const [now, setNow] = useState(() => Date.now())
  const target = until?.getTime()
  useEffect(() => {
    if (target === undefined) return
    const timer = setInterval(() => {
      setNow(Date.now())
      if (Date.now() >= target) clearInterval(timer)
    }, SECOND)
    return () => clearInterval(timer)
  }, [target])
  return target === undefined ? '' : clock(Math.max(0, Math.ceil((target - now) / SECOND)))
}

function clock(seconds: number): string {
  const twoDigits = (value: number) => String(value).padStart(2, '0')
  const minutes = Math.floor(seconds / 60)
  const rest = twoDigits(seconds % 60)
  return minutes < 60 ? `${minutes}:${rest}` : `${Math.floor(minutes / 60)}:${twoDigits(minutes % 60)}:${rest}`
}
