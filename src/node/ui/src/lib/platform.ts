/** 界面运行在哪个系统上：用词、字体、滚动条与窗口顶栏的留白按它区分，数据与行为不区分。 */
export type Platform = 'macos' | 'windows'

let current: Platform = detect(navigator.userAgent)

function detect(userAgent: string): Platform {
  return userAgent.includes('Windows') ? 'windows' : 'macos'
}

export function platform(): Platform {
  return current
}

/** 只在启动时调用：模拟数据可以指定另一个平台来检查排版。 */
export function setPlatform(value: Platform = current): void {
  current = value
  document.documentElement.dataset.platform = value
}

/** 菜单快捷键的主修饰键是否按下（⌘ 或 Ctrl）。 */
export function hasCommandModifier(event: Pick<KeyboardEvent, 'metaKey' | 'ctrlKey' | 'altKey'>): boolean {
  if (event.altKey) return false
  return current === 'macos' ? event.metaKey && !event.ctrlKey : event.ctrlKey && !event.metaKey
}
