/** 设置窗口：八页，每页一个文件（pages/）。 */
import { Cpu, Eye, Gauge, Hand, MonitorSmartphone, Settings, Sparkles, Wrench, type LucideIcon } from 'lucide-react'
import { Tabs } from 'radix-ui'
import { lazy, Suspense, useState, type ReactNode } from 'react'
import { LoadingState } from '@/components/states'
import { NodeService, SettingsPage, Window } from '@/gen/amai/node/v1/node_pb'
import { t } from '@/lib/i18n'
import { useSettingsShortcut } from '@/lib/settings-window'
import { useWatch } from '@/lib/streams'
import { SettingsNavigation } from './shared/navigation'

interface Page {
  id: SettingsPage
  title: () => string
  icon: LucideIcon
  content: React.LazyExoticComponent<() => ReactNode>
}

const PAGES: readonly Page[] = [
  { id: SettingsPage.GENERAL, title: () => t('通用'), icon: Settings, content: lazy(() => import('./pages/general')) },
  { id: SettingsPage.PERCEPTION, title: () => t('感知'), icon: Eye, content: lazy(() => import('./pages/perception')) },
  { id: SettingsPage.MODEL, title: () => t('模型'), icon: Cpu, content: lazy(() => import('./pages/model')) },
  { id: SettingsPage.ASSISTANT, title: () => t('助手'), icon: Sparkles, content: lazy(() => import('./pages/assistant')) },
  { id: SettingsPage.PRIVACY, title: () => t('隐私'), icon: Hand, content: lazy(() => import('./pages/privacy')) },
  { id: SettingsPage.DEVICES, title: () => t('设备'), icon: MonitorSmartphone, content: lazy(() => import('./pages/devices')) },
  { id: SettingsPage.STATUS, title: () => t('运行状态'), icon: Gauge, content: lazy(() => import('./pages/status')) },
  { id: SettingsPage.ADVANCED, title: () => t('高级'), icon: Wrench, content: lazy(() => import('./pages/advanced')) },
]

/** 上次停在哪一页，下次打开时还在那里。 */
const STORAGE_KEY = 'amai.settings-page'

function known(id: number): SettingsPage {
  return PAGES.find((page) => Number(page.id) === id)?.id ?? SettingsPage.GENERAL
}

export function SettingsWindow() {
  const [current, setCurrent] = useState<SettingsPage>(() => known(Number(localStorage.getItem(STORAGE_KEY))))
  const show = (id: number) => {
    setCurrent(known(id))
    localStorage.setItem(STORAGE_KEY, String(id))
  }
  useWatch(NodeService.method.watchNavigation, { window: Window.SETTINGS }, ({ destination }) => {
    // 菜单里的「设置…」不指明哪一页：停在上次的那一页。
    if (destination.case === 'settingsPage' && destination.value !== SettingsPage.UNSPECIFIED) show(destination.value)
  })
  useSettingsShortcut()
  return (
    <Tabs.Root value={String(current)} onValueChange={(value) => show(Number(value))} className="flex h-full flex-col">
      <Tabs.List aria-label={t('设置')} className="flex shrink-0 justify-center gap-0.5 border-b border-border px-2 py-1.5">
        {PAGES.map(({ id, title, icon: Icon }) => (
          <Tabs.Trigger
            key={id}
            value={String(id)}
            // 用鼠标换页不拿走焦点：Radix 在按下时用脚本聚焦，浏览器会当成在用键盘，给点过的标签画上焦点的边框。
            onMouseDown={(event) => event.preventDefault()}
            onClick={() => show(id)}
            className="flex min-w-[62px] flex-col items-center gap-0.5 rounded-compact px-2 py-1 text-sub text-muted-foreground hover:bg-accent data-[state=active]:bg-accent data-[state=active]:text-link"
          >
            <Icon className="icon-20" strokeWidth={1.6} aria-hidden />
            {title()}
          </Tabs.Trigger>
        ))}
      </Tabs.List>
      {PAGES.map(({ id, content: Content }) => (
        <Tabs.Content key={id} value={String(id)} tabIndex={-1} className="flex min-h-0 flex-1 flex-col">
          <Suspense fallback={<LoadingState />}>
            <SettingsNavigation value={show}>
              <Content />
            </SettingsNavigation>
          </Suspense>
        </Tabs.Content>
      ))}
    </Tabs.Root>
  )
}
