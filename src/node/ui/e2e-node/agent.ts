/**
 * 「另一台机器」上的 Amai Agent：真的 `amai-agent`，只有它的执行层是模拟的（amai-agent 的 cmd/mock-acp，不调用任何模型），经 TLS 与
 * 配对才连得到。问题的最后一行决定模拟的执行层做什么：`SEEN <词>` 答它收到过没有，`RUN <命令>` 先请求批准，`SLEEP` 一直执行，
 * `CALL <工具> <参数>` 真的调用一次工具，`LOOK` 说收到了怎样的图片，`TAKE` 等着中途再说的一句，其余原样说回来。
 *
 * 需要 `AMAI_AGENT_BIN`、`AMAI_AGENT_MOCK`（mock-acp）与 `AMAI_AGENT_RUNTIME`（装好的 ACPX）。它不能在 Windows 上运行：在那里检查时
 * 让它运行在别的机器上，把两个端口转过来，用 `AMAI_AGENT_AT` 给出它的配对地址、自己的接口与令牌，以逗号分开。
 * 那时各个测试用的是同一份，里面会留着前一个测试的对话：每次换一份新的，一次只跑一个测试（`-g`）。
 */
import { mkdtempSync, rmSync } from 'node:fs'
import { join } from 'node:path'
import { Agent } from '../../../../scripts/node/agent.mjs'

const { AMAI_AGENT_AT: elsewhere, AMAI_AGENT_BIN: program, AMAI_AGENT_MOCK: mock, AMAI_AGENT_RUNTIME: runtime } = process.env

export const isAgentAvailable = Boolean(elsewhere ?? (program && mock && runtime))

export interface RunningAgent {
  /** 用户在另一台设备上输入的地址。 */
  address: string
  /** 它显示的验证码。 */
  code: () => Promise<string>
  stop: () => Promise<void>
}

export async function startAgent(): Promise<RunningAgent> {
  if (elsewhere) {
    const [address, api, token] = elsewhere.split(',') as [string, string, string]
    const code = async () => {
      const response = await fetch(`http://${api}/v1/pairing`, { headers: { authorization: `Bearer ${token}` } })
      return ((await response.json()) as { code: string }[]).at(-1)!.code
    }
    return { address, code, stop: () => Promise.resolve() }
  }
  // 执行层的 socket 路径有长度上限，不能放在系统的临时目录里。
  const directory = mkdtempSync('/tmp/amai-ui-agent-')
  const agent = new Agent(program!, join(directory, 'home'), { remote: true, mock: mock!, runtime: runtime! })
  await agent.prepare()
  await agent.start()
  return {
    address: agent.address,
    code: () => agent.code(),
    stop: async () => {
      await agent.stop()
      rmSync(directory, { recursive: true, force: true, maxRetries: 5 })
    },
  }
}
