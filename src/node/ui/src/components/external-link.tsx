import type { ComponentProps } from 'react'
import { NodeService, type KnownPage } from '@/gen/amai/node/v1/node_pb'
import { call } from '@/lib/rpc'
import { cn } from '@/lib/utils'

type ExternalLinkProps = Omit<ComponentProps<'button'>, 'type' | 'onClick'> & ({ href: string; page?: undefined } | { page: KnownPage; href?: undefined })

/**
 * 用系统的浏览器打开的链接。页面里没有普通的 `<a href>`：在网页视图里跳转会离开应用，也绕过 Node 对地址的检查。
 */
export function ExternalLink({ href, page, className, ...props }: ExternalLinkProps) {
  const open = async () => {
    try {
      await call(NodeService.method.openExternal, { target: page === undefined ? { case: 'url', value: href } : { case: 'page', value: page } })
    } catch {
      // Node 拒绝了这个地址（不是 http 或 https），或没有浏览器：没有可以给用户的下一步，保持不动。
    }
  }
  return <button type="button" role="link" title={href} className={cn('text-left text-link hover:underline', className)} onClick={open} {...props} />
}
