import { useEffect, useEffectEvent } from 'react'
import { t } from '@/lib/i18n'
import { isComposing } from '@/lib/platform'
import { isJoinLocked, JoinActions, JoinStepContent, useJoin } from './join-flow'

/** 与对话框（join-dialog.tsx）是同一个过程，放在自己的窗口里。标题写在窗口的标题栏上，这里只给读屏软件。 */
export function JoinWindow() {
  const join = useJoin()
  // 等 Node 收到再关：窗口一关，还没有送到的调用就取消了。
  const cancel = () => join.cancel(() => window.close())

  const handleKey = useEffectEvent((event: KeyboardEvent) => {
    if (event.key !== 'Escape' || isComposing(event) || isJoinLocked(join)) return
    event.preventDefault()
    cancel()
  })
  useEffect(() => {
    const listener = (event: KeyboardEvent) => handleKey(event)
    window.addEventListener('keydown', listener)
    return () => window.removeEventListener('keydown', listener)
  }, [])

  return (
    <main className="flex h-full flex-col gap-3.5 p-[22px] text-body">
      <h1 className="sr-only">{t('连接到另一台 Mac 上的 Amai')}</h1>
      {/* 两边留出焦点环的位置，不被滚动区域裁掉 */}
      <div className="-m-1 min-h-0 flex-1 overflow-y-auto p-1">
        <JoinStepContent join={join} />
      </div>
      <footer className="flex shrink-0 justify-end gap-2 windows:flex-row-reverse windows:justify-start">
        <JoinActions join={join} onCancel={cancel} onDone={() => window.close()} />
      </footer>
    </main>
  )
}
