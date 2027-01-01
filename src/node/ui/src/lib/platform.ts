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

/**
 * 这次按键归输入法：正在组字，或者正好结束了组字（回车确认、Esc 取消）。WebKit 先结束组字、再发这次按键，
 * 那时 `isComposing` 已经是 false，只有 `keyCode` 229 认得出来。
 */
export function isComposing(event: Pick<KeyboardEvent, 'isComposing' | 'keyCode'>): boolean {
  return event.isComposing || event.keyCode === 229
}

/** 菜单快捷键的主修饰键是否按下（⌘ 或 Ctrl）。 */
export function hasCommandModifier(event: Pick<KeyboardEvent, 'metaKey' | 'ctrlKey' | 'altKey'>): boolean {
  if (event.altKey) return false
  return current === 'macos' ? event.metaKey && !event.ctrlKey : event.ctrlKey && !event.metaKey
}
