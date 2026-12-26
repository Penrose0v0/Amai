import { initials } from './person-text'

/** 名称首字的圆形标记：让人物一眼和普通的记忆条目区分开。颜色是中性的，不按人着色——颜色会让人以为它有含义。 */
export function Monogram({ name, size }: { name: string; size: number }) {
  return (
    <span
      aria-hidden
      className="inline-flex shrink-0 items-center justify-center rounded-full bg-secondary font-medium text-muted-foreground"
      style={{ width: size, height: size, fontSize: size * 0.4, fontFamily: 'ui-rounded, var(--font-interface)' }}
    >
      {initials(name)}
    </span>
  )
}
