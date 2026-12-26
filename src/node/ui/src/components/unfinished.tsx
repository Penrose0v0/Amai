/** 还没有做的页面。写明归哪个文件，做的人只替换那个文件；全部做完之后删掉这个组件。 */
export function Unfinished({ file }: { file: string }) {
  return (
    <div className="flex flex-1 items-center justify-center p-6">
      <code className="font-mono text-callout text-faint-foreground">src/windows/{file}</code>
    </div>
  )
}
