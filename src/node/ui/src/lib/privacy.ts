/**
 * 隐私等级、它的由来与"会开放给谁"的写法。等级的名称与说明只在这里出现。
 *
 * 契约里 UNSPECIFIED 是"还没有分类"，不是异常。界面不认识的等级照实显示编号，不猜它的含义。
 */
import { PrivacyLevel } from '@/gen/amai/v1/common_pb'
import { t } from './i18n'

/** 从低到高，用户可以设定的全部等级。 */
export const ASSIGNABLE_LEVELS = [PrivacyLevel.L0, PrivacyLevel.L1, PrivacyLevel.L2, PrivacyLevel.L3, PrivacyLevel.L4] as const

/** 可以授予助手与外部 Agent 的上限：L3、L4 与未分类的内容不对它们开放。 */
export const GRANTABLE_LEVELS = [PrivacyLevel.L0, PrivacyLevel.L1, PrivacyLevel.L2] as const

/** 新建授权时的上限。高于它（L2）要用户单独确认。 */
export const DEFAULT_CEILING = PrivacyLevel.L1

export function privacyLevelName(level: PrivacyLevel): string {
  switch (level) {
    case PrivacyLevel.UNSPECIFIED:
      return t('未分类')
    case PrivacyLevel.L0:
      return t('L0 低')
    case PrivacyLevel.L1:
      return t('L1 中')
    case PrivacyLevel.L2:
      return t('L2 高')
    case PrivacyLevel.L3:
      return t('L3 极高')
    case PrivacyLevel.L4:
      return t('L4 受保护')
    default:
      return `L${(level as number) - 1}`
  }
}

/** 这个等级的内容会开放给谁。 */
export function privacyLevelAudience(level: PrivacyLevel): string {
  switch (level) {
    case PrivacyLevel.UNSPECIFIED:
      return t('内容刚保存时都是未分类的，等级由 Amai 的记忆模型标上。在那之前不会开放给助手和外部 Agent。')
    case PrivacyLevel.L0:
      return t('低敏感：泄露后几乎不会造成伤害，例如偏好、常用工具、自己工作的主题和进度，以及不涉及具体某个人的一般内容。助手和外部 Agent 获得授权后可以读取。')
    case PrivacyLevel.L1:
      return t('中敏感：可能造成有限、可以挽回的伤害，例如姓名、联系方式、所属机构、带时间地点的日程、普通的身体状态。助手和外部 Agent 获得授权后可以读取，这是默认的上限。')
    case PrivacyLevel.L2:
      return t('高敏感：可能造成严重伤害，例如医疗信息、具体的财务数字、住址、求职与机密信息。助手和外部 Agent 需要你另外确认之后才能读取。')
    case PrivacyLevel.L3:
      return t('极高敏感：可能造成严重且难以挽回的伤害，例如心理健康、性取向、法律与刑事事务。不会开放给助手或任何外部 Agent，也不能授权。')
    case PrivacyLevel.L4:
      return t('绝不发送给云端模型，也不会开放给助手或任何外部 Agent，只在这台 Mac 上处理。')
    default:
      return t('不会开放给助手或任何外部 Agent。')
  }
}

/**
 * 等级的由来。契约里是字符串：`user`、`rule:<规则>`（从旧数据带来的初值是 `rule:migration`）、`inherited`、`auto:llm:<模型>`、
 * `auto:rules-<版本>`、`auto:l4-<版本>`（发给云端模型之前的本地检测）。
 * 还没有分类、也没有可说的由来时为 undefined：那是内容刚保存时的常态，不需要标注。
 */
export function privacyBasisName(basis: string, level: PrivacyLevel): string | undefined {
  const classified = level !== PrivacyLevel.UNSPECIFIED
  if (basis === 'user') return t('用户设定')
  if (basis === 'inherited') return t('继承自来源')
  if (basis.startsWith('rule:')) return basis === 'rule:migration' ? t('迁移时的初值') : t('预设规则')
  if (basis.startsWith('auto:llm:')) return classified ? t('由模型分类') : t('模型未能判断')
  if (!classified || !basis.startsWith('auto:')) return undefined
  if (basis.startsWith('auto:l4-')) return t('本地检测')
  return basis.startsWith('auto:rules') ? t('本地规则') : t('自动分类')
}

/** 给出等级的模型，作为由来的补充说明。 */
export function classifyingModel(basis: string): string | undefined {
  return /^auto:llm:(.+)$/.exec(basis)?.[1]
}
