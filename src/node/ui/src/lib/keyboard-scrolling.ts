/** 焦点能停留的。落在一块里面任何一个上时，方向键就能滚动这一块。 */
const CONTROLS = 'a[href], button, input, select, textarea, [tabindex]:not([tabindex="-1"])'

/**
 * 只供阅读、又长得要滚动的一块：里面没有控件时，它自己成为 Tab 的一站，才能用方向键滚动。当作 `ref` 用。
 *
 * Chromium 会自己这样做，WebKit 不会；对话框又只让焦点在控件之间移动，两个都到不了。
 * 占满窗口或对话框宽度的，焦点的边框要画在里面（`-outline-offset-3`），画在外面就被裁掉了。
 */
export function scrollableByKeyboard(element: HTMLElement | null): (() => void) | undefined {
  // 时间线上的笔记整个是一个按钮，里面不能再有停留的地方。
  if (!element || element.closest('button')) return undefined
  const update = () => {
    const overflows = element.scrollHeight > element.clientHeight || element.scrollWidth > element.clientWidth
    if (overflows && !element.querySelector(CONTROLS)) element.tabIndex = 0
    // 焦点正在它上面时不收回：收回会让焦点落空。
    else if (document.activeElement !== element) element.removeAttribute('tabindex')
  }
  update()
  // 内容变长时它自己的大小不变，里面的会变。
  const observer = new ResizeObserver(update)
  for (const part of [element, ...element.children]) observer.observe(part)
  return () => observer.disconnect()
}
