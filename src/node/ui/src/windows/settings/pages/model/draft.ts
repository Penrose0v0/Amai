import { useState } from 'react'

/**
 * 改动先留在草稿里，保存之后才生效。没有改过的项跟着 Hub：别的设备改了设置，这里显示的是新的取值，保存时也不会把旧的写回去。
 */
export function useDraft<T extends object>(saved: T) {
  const [edits, setEdits] = useState<Partial<T>>({})
  const draft: T = { ...saved, ...edits }
  return {
    draft,
    /** 有没有还没保存的改动。改了又改回来的不算。 */
    dirty: differs(draft, saved),
    change: (next: Partial<T>) => setEdits((current) => ({ ...current, ...next })),
    /** 保存成功之后调用。等待保存期间又改了的项留在草稿里。 */
    settle: (submitted: T) =>
      setEdits((current) => {
        const later = Object.entries(current).filter(([key, value]) => !same(value, submitted[key as keyof T]))
        return Object.fromEntries(later) as Partial<T>
      }),
  }
}

export function differs<T extends object>(a: T, b: T): boolean {
  return Object.entries(a).some(([key, value]) => !same(value, b[key as keyof T]))
}

/** 输入框里首尾的空白不算改动：保存时会去掉。 */
function same(a: unknown, b: unknown): boolean {
  return typeof a === 'string' && typeof b === 'string' ? a.trim() === b.trim() : a === b
}
