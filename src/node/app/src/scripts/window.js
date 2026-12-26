// 页面对自己所在的窗口的请求，交给外壳去做（window_requests.rs）。
//
// 拖动：带 data-tauri-drag-region 的地方像标题栏一样拖动窗口、双击缩放。属性的写法同 Tauri：空或 true 只算元素自己露出来的地方，
// deep 连同里面的内容，false 排除；按钮、链接、输入框始终不拖。不用 Tauri 自带的那一段：它拖动的是网页视图所属的窗口，助手面板的
// 网页视图放在另一个面板里；双击也不看系统的设置。在捕获阶段拦下，自带的那一段就收不到。
//
// 关闭：window.close()。
;(() => {
  const CONTROL =
    'a, button, input, select, textarea, label, summary, [contenteditable=""], [contenteditable="true"], ' +
    '[role="button"], [role="link"], [role="menuitem"], [role="tab"], [role="radio"], [role="checkbox"], [role="switch"]'

  function draggable(event) {
    if (event.button !== 0 || !(event.target instanceof Element)) return false
    for (let element = event.target; element; element = element.parentElement) {
      if (element.matches(CONTROL)) return false
      const region = element.getAttribute('data-tauri-drag-region')
      if (region === null) continue
      if (region === 'false') return false
      return region === 'deep' || element === event.target
    }
    return false
  }

  const ask = (request) => window.webkit.messageHandlers.amaiWindow.postMessage(request)
  let pressed = null

  window.addEventListener(
    'mousedown',
    (event) => {
      pressed = null
      if (!draggable(event)) return
      event.preventDefault()
      event.stopImmediatePropagation()
      if (event.detail === 2) pressed = { x: event.clientX, y: event.clientY }
      else ask('drag')
    },
    true,
  )
  // 系统的标题栏在松开时才缩放，移动过就不算双击。
  window.addEventListener(
    'mouseup',
    (event) => {
      if (pressed && pressed.x === event.clientX && pressed.y === event.clientY) ask('double-click')
      pressed = null
    },
    true,
  )
  window.close = () => ask('close')
})()
