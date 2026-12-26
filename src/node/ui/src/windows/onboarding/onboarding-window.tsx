/**
 * 首次使用引导：语言 → 会记录什么、数据去向 → 权限 → 记忆模型 → 助手与检索 → 开始记录。
 *
 * 完成之前不记录任何内容，最后一页的按钮才开始。完成之后由外壳关掉窗口。
 */
import { useMutation } from '@tanstack/react-query'
import { useEffect, useEffectEvent, useState } from 'react'
import { InlineError, LoadingState } from '@/components/states'
import { Button } from '@/components/ui/button'
import { NodeService, type NodeStatus } from '@/gen/amai/node/v1/node_pb'
import { errorText } from '@/lib/errors'
import { useUpdateHubSettings } from '@/lib/hub-settings'
import { t } from '@/lib/i18n'
import { scrollableByKeyboard } from '@/lib/keyboard-scrolling'
import { hasOpenLayer } from '@/lib/list-navigation'
import { useNodeStatus } from '@/lib/node-status'
import { rpcMutation } from '@/lib/rpc'
import { cn } from '@/lib/utils'
import { forgetProgress, moved, restoreProgress, saveProgress, stepsFor, within, type Progress, type Step } from './progress'
import { AssistantStep } from './steps/assistant'
import { DoneStep } from './steps/done'
import { MemoryModelStep } from './steps/memory-model'
import { PermissionStep } from './steps/permission'
import { PrivacyStep } from './steps/privacy'
import { WelcomeStep } from './steps/welcome'

export function OnboardingWindow() {
  const status = useNodeStatus()
  return <main className="flex h-full flex-col">{status ? <Onboarding status={status} /> : <LoadingState />}</main>
}

function Onboarding({ status }: { status: NodeStatus }) {
  const steps = stepsFor(status)
  const [saved, setSaved] = useState(restoreProgress)
  const progress = within(steps, saved)
  const { step, memoryModel } = progress
  const position = steps.indexOf(step)

  const update = (next: Progress) => {
    setSaved(next)
    saveProgress(next)
  }
  const back = () => update(moved(steps, progress, -1))
  const next = () => update(moved(steps, progress, 1))

  /** 不想现在选模型：只保存屏幕记录，不生成记忆。 */
  const postpone = useUpdateHubSettings()
  const finish = useMutation({
    ...rpcMutation(NodeService.method.finishOnboarding),
    // 完成之后窗口随时会被关掉，等不到回答：先忘掉停在哪里，没有完成时再记回来。
    onMutate: forgetProgress,
    onError: () => saveProgress(progress),
  })
  const finishing = finish.isPending || finish.isSuccess
  const relaunches = status.permissions.some(({ needsRelaunch }) => needsRelaunch)

  // 没能记下"稍后设置"时已经说明了原因，也可以往下走：连不上 Hub 不该挡住记录。
  const decided = memoryModel !== 'undecided' || postpone.isError
  const canAdvance = (step !== 'memoryModel' || decided) && !postpone.isPending
  const advance = () => {
    if (step !== 'done') next()
    else if (!finishing) finish.mutate({})
  }
  // 记忆模型与助手两步里回车留给「保存并应用」。
  useReturnKey(() => {
    if (step !== 'memoryModel' && step !== 'assistant') advance()
  })

  return (
    <>
      <div
        role="progressbar"
        aria-label={t('首次使用引导')}
        aria-valuemin={1}
        aria-valuemax={steps.length}
        aria-valuenow={position + 1}
        aria-valuetext={t('第 {0} 步，共 {1} 步', position + 1, steps.length)}
        className="flex shrink-0 gap-1.5 px-7 pt-3.5 pb-3"
      >
        {steps.map((id, index) => (
          <span key={id} className={cn('h-[3px] flex-1 rounded-full', index <= position ? 'bg-primary' : 'bg-secondary')} />
        ))}
      </div>

      {/* 换一步就换一个滚动区，从顶上开始。 */}
      <div key={step} ref={scrollableByKeyboard} className="min-h-0 flex-1 overflow-y-auto px-8 pt-2 pb-4 focus-visible:-outline-offset-3">
        {stepContent(step, status, progress, relaunches, () => update({ ...progress, memoryModel: 'applied' }))}
      </div>

      <footer className="shrink-0 border-t border-border px-7 py-3.5">
        {step === 'memoryModel' && postpone.isError ? <InlineError className="mb-2" error={t('保存配置失败：{0}', errorText(postpone.error))} /> : null}
        {finish.isError ? <InlineError className="mb-2" error={finish.error} /> : null}
        <div className="flex items-center gap-2">
          {position > 0 ? (
            <Button size="medium" disabled={postpone.isPending || finishing} onClick={back}>
              {t('上一步')}
            </Button>
          ) : null}
          <div className="ml-auto flex items-center gap-2">
            {step === 'memoryModel' && memoryModel !== 'applied' ? (
              <Button
                size="medium"
                disabled={postpone.isPending}
                onClick={() =>
                  postpone.mutate(
                    { paths: ['memory_generation_enabled'], settings: { memoryGenerationEnabled: false } },
                    { onSuccess: () => update(moved(steps, { step, memoryModel: 'later' }, 1)) },
                  )
                }
              >
                {t('稍后设置')}
              </Button>
            ) : null}
            <Button size="medium" variant="primary" disabled={!canAdvance || finishing} onClick={advance}>
              {step !== 'done' ? t('下一步') : finish.data?.relaunching ? t('正在重新启动…') : relaunches ? t('开始记录并重新启动') : t('开始记录')}
            </Button>
          </div>
        </div>
      </footer>
    </>
  )
}

function stepContent(step: Step, status: NodeStatus, { memoryModel }: Progress, relaunches: boolean, onApplied: () => void) {
  switch (step) {
    case 'welcome':
      return <WelcomeStep hub={status.hub} />
    case 'privacy':
      return <PrivacyStep hub={status.hub} />
    case 'permission':
      return <PermissionStep permissions={status.permissions} />
    case 'memoryModel':
      return <MemoryModelStep applied={memoryModel === 'applied'} onApplied={onApplied} />
    case 'assistant':
      return <AssistantStep />
    case 'done':
      return <DoneStep status={status} memoryModel={memoryModel} relaunches={relaunches} />
  }
}

/** 焦点在这些控件上时回车归它们。选定一项的回车传到窗口时，列表往往已经关了，不能只看有没有开着的弹出层。 */
const OWN_RETURN_KEY = 'button, input, textarea, select, [role="combobox"], [role="option"]'

/** 回车等于按下窗口的主按钮，焦点不必先移过去。 */
function useReturnKey(action: () => void): void {
  const handle = useEffectEvent((event: KeyboardEvent) => {
    if (event.key !== 'Enter' || event.repeat || event.defaultPrevented || event.metaKey || event.ctrlKey || event.altKey || event.shiftKey) return
    if ((event.target instanceof Element && event.target.closest(OWN_RETURN_KEY)) || hasOpenLayer()) return
    event.preventDefault()
    action()
  })
  useEffect(() => {
    const listener = (event: KeyboardEvent) => handle(event)
    window.addEventListener('keydown', listener)
    return () => window.removeEventListener('keydown', listener)
  }, [])
}
