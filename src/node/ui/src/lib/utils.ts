import { clsx, type ClassValue } from 'clsx'
import { extendTailwindMerge } from 'tailwind-merge'

// 自己加的字号（见 styles/theme.css）要告诉 tailwind-merge，否则它把 `text-body` 与 `text-muted-foreground` 当成同一类互相覆盖。
const merge = extendTailwindMerge({
  extend: {
    classGroups: {
      'font-size': [{ text: ['display', 'title1', 'title2', 'title3', 'headline', 'body', 'callout', 'sub', 'caption'] }],
    },
  },
})

/** 合并类名：后面的覆盖前面同一类的。 */
export function cn(...inputs: ClassValue[]): string {
  return merge(clsx(inputs))
}
