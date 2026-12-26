import { useApps } from '@/lib/apps'
import { cn } from '@/lib/utils'

/** 应用图标；本机没有装这个应用时什么都不占位。旁边总有应用的名称，所以图标本身不需要说明。 */
export function AppIcon({ appId, size = 16, className }: { appId: string | undefined; size?: number; className?: string }) {
  const [app] = useApps(appId ? [appId] : [])
  if (!app?.icon) return null
  return <img src={app.icon} alt="" width={size} height={size} className={cn('shrink-0', className)} />
}

/** 一条活动涉及的应用：前几个的图标，加上名称。放不下时在末尾截断。 */
export function AppList({ appIds, limit = 3, className }: { appIds: readonly string[]; limit?: number; className?: string }) {
  const apps = useApps(appIds.slice(0, limit))
  if (apps.length === 0) return null
  const rest = appIds.length - apps.length
  return (
    <span className={cn('inline-flex min-w-0 items-center gap-[5px]', className)}>
      <span className="flex shrink-0 gap-0.5">
        {apps.map((app) => (app.icon ? <img key={app.id} src={app.icon} alt="" width={14} height={14} /> : null))}
      </span>
      <span className="truncate">
        {apps.map((app) => app.name).join(' · ')}
        {rest > 0 ? ` +${rest}` : ''}
      </span>
    </span>
  )
}
