import { useState } from 'react'
import { FormRow, FormSection } from '@/components/form'
import { PrivacyLegend, PrivacyTopicExamples } from '@/components/privacy'
import { Button } from '@/components/ui/button'
import { Dialog, DialogClose, DialogContent } from '@/components/ui/dialog'
import { t } from '@/lib/i18n'

/** 隐私等级是什么意思。这一页处处用到 L0–L4，放在最前面。 */
export function LevelsSection() {
  const [open, setOpen] = useState(false)
  return (
    <FormSection title={t('隐私等级')}>
      <FormRow label={t('等级说明')} description={t('每个等级会开放给谁、哪些内容是 L4，以及各个主题的例子。')}>
        <Button aria-label={`${t('查看')}: ${t('等级说明')}`} onClick={() => setOpen(true)}>
          {t('查看')}
        </Button>
      </FormRow>
      <Dialog open={open} onOpenChange={setOpen}>
        <DialogContent
          title={t('等级说明')}
          className="w-[540px]"
          footer={
            <DialogClose asChild>
              <Button size="medium">{t('关闭')}</Button>
            </DialogClose>
          }
        >
          <div className="flex flex-col gap-6 select-text">
            <PrivacyLegend />
            <ProtectedContent />
            <section className="flex flex-col gap-2.5">
              <h2 className="text-headline">{t('各主题的等级示例')}</h2>
              <PrivacyTopicExamples />
            </section>
          </div>
        </DialogContent>
      </Dialog>
    </FormSection>
  )
}

/** L4 由保存之前的本地规则判定，名单与字样是内置的。内容与 `src/node/core/src/rules/l4.rs` 一致。 */
function ProtectedContent() {
  return (
    <section className="flex flex-col gap-1.5 text-callout">
      <h2 className="text-headline">{t('哪些内容是 L4')}</h2>
      <p>{t('L4 由本地规则在保存之前判定，不经过任何模型。下面这些内容是 L4：')}</p>
      <ul className="flex list-disc flex-col gap-1 pl-5">
        <li>{t('含有密码、验证码、助记词、私钥、API Key、访问令牌或银行卡安全码等字样的整行文字；')}</li>
        <li>{t('密码管理器里的全部内容，例如 1Password、Bitwarden、LastPass、Dashlane 和 KeePass；')}</li>
        <li>{t('你自己设成 L4 的内容。')}</li>
      </ul>
      <p>{t('规则只认得这些字样和应用：没有字样可依据的敏感内容会漏掉，普通的文字也可能被误拦。每一块文字的等级都可以在「屏幕记录」里修改。')}</p>
      <p>{t('写法固定、能直接认出来的密钥和令牌，在保存之前就已经涂掉，不会留下原文。')}</p>
    </section>
  )
}
