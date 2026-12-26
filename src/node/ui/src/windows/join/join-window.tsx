import { t } from '@/lib/i18n'
import { JoinActions, JoinStepContent, useJoin } from './join-flow'

export function JoinWindow() {
  const join = useJoin()
  return (
    <main className="flex h-full flex-col gap-3.5 p-[22px] text-body">
      <h1 className="text-title3 font-semibold">{t('连接到另一台 Mac 上的 Amai')}</h1>
      {/* 两边留出焦点环的位置，不被滚动区域裁掉 */}
      <div className="-mx-1 min-h-0 flex-1 overflow-y-auto px-1 pb-1">
        <JoinStepContent join={join} />
      </div>
      <footer className="flex shrink-0 justify-end gap-2 windows:flex-row-reverse windows:justify-start">
        <JoinActions join={join} />
      </footer>
    </main>
  )
}
