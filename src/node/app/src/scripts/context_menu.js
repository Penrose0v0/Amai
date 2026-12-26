// 网页视图自带的右键菜单里是"重新载入""后退"一类与应用无关的命令。只在能编辑、选中了文字的地方留着（拷贝、粘贴、查询）。
// 在冒泡的最后处理：页面自己的右键菜单已经处理过的，这里不再管。
window.addEventListener('contextmenu', (event) => {
  if (event.defaultPrevented) return
  const target = event.target instanceof Element ? event.target : null
  const editable = target?.closest('input, textarea, [contenteditable=""], [contenteditable="true"]')
  const selected = window.getSelection()?.toString()
  if (!editable && !selected) event.preventDefault()
})
