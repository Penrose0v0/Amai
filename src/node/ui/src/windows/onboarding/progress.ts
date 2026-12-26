/**
 * 引导走到了哪里：有哪几步、能不能往下走。
 *
 * 途中应用可能重新启动（系统在授权之后要求重新打开，或者连接了另一台设备），窗口也可能先被关掉：记下停在哪一步，回来时接着走。
 * 只记步骤与决定，用户填写的内容不留在这里。
 */
import { PermissionState, type NodeStatus } from '@/gen/amai/node/v1/node_pb'

const STEPS = ['welcome', 'privacy', 'permission', 'memoryModel', 'assistant', 'done'] as const
export type Step = (typeof STEPS)[number]

/** 记忆模型这一步用户做了什么。不替用户决定：保存一个模型，或明确选了稍后设置，才能往下走。 */
const DECISIONS = ['undecided', 'applied', 'later'] as const
export type ModelDecision = (typeof DECISIONS)[number]

export interface Progress {
  step: Step
  memoryModel: ModelDecision
}

const START: Progress = { step: 'welcome', memoryModel: 'undecided' }

/**
 * 要走的几步。不需要授权的系统没有权限这一步；连着别的设备上的 Hub 时没有记忆模型与助手两步，它们的设置在那台设备上。
 */
export function stepsFor({ hub, permissions }: Pick<NodeStatus, 'hub' | 'permissions'>): Step[] {
  // 刚启动时还没有读到权限，列表是空的：不当成不需要。
  const needsNoPermission = permissions.length > 0 && permissions.every(({ state }) => state === PermissionState.NOT_REQUIRED)
  return STEPS.filter((step) => {
    if (step === 'permission') return !needsNoPermission
    return step === 'memoryModel' || step === 'assistant' ? !hub?.remote : true
  })
}

/** 停下的那一步现在没有了（途中换了 Hub）时从头开始。 */
export function within(steps: readonly Step[], progress: Progress): Progress {
  return steps.includes(progress.step) ? progress : START
}

/** 前后走一步；到头了留在原处。 */
export function moved(steps: readonly Step[], progress: Progress, offset: 1 | -1): Progress {
  const step = steps[steps.indexOf(progress.step) + offset]
  return step ? { ...progress, step } : progress
}

const STORAGE_KEY = 'amai.onboarding'

export function restoreProgress(): Progress {
  const [savedStep, savedDecision] = (localStorage.getItem(STORAGE_KEY) ?? '').split(' ')
  const step = STEPS.find((known) => known === savedStep)
  const memoryModel = DECISIONS.find((known) => known === savedDecision)
  return step && memoryModel ? { step, memoryModel } : START
}

export function saveProgress({ step, memoryModel }: Progress): void {
  localStorage.setItem(STORAGE_KEY, `${step} ${memoryModel}`)
}

/** 引导完成时，以及从设置里重新打开它之前：下次从头开始。 */
export function forgetProgress(): void {
  localStorage.removeItem(STORAGE_KEY)
}
