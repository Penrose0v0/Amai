/** `agent.mjs` 里界面的端到端测试用到的部分。 */
export class Agent {
  constructor(program: string, home: string, options?: { port?: number; remote?: boolean; mock?: string; runtime?: string })
  readonly address: string
  prepare(): Promise<void>
  start(): Promise<object>
  stop(): Promise<number | string>
  code(): Promise<string>
}
