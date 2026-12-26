// 带 data-tauri-drag-region 的地方像标题栏一样拖动窗口。属性的写法与 window.js（macOS）相同：空或 true 只算元素自己露出来的地方，
// deep 连同里面的内容，false 排除；按钮、链接、输入框始终不拖。拖动由系统做，页面不需要任何窗口的权限。
;(() => {
  const CONTROL =
    'a, button, input, select, textarea, label, summary, [contenteditable=""], [contenteditable="true"], ' +
    '[role="button"], [role="link"], [role="menuitem"], [role="tab"], [role="radio"], [role="checkbox"], [role="switch"]'
  const REGION = '[data-tauri-drag-region]'
  const sheet = new CSSStyleSheet()
  sheet.replaceSync(`
    ${REGION} { app-region: drag; }
    ${REGION}:not([data-tauri-drag-region='deep']) > :not(${REGION}), [data-tauri-drag-region='false'] { app-region: no-drag; }
    ${CONTROL} { app-region: no-drag !important; }
  `)
  document.adoptedStyleSheets = [...document.adoptedStyleSheets, sheet]
})()
