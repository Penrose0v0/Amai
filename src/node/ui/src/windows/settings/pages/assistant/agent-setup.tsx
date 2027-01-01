/** 选用一个 Amai Agent，再设置它用什么执行层、能读哪些个人记忆。设置的助手页与首次使用引导共用，放在 `FormPage` 里。 */
import { useState } from 'react'
import { useAgentState } from '@/lib/agent'
import { AgentBackendSection } from './backend'
import { AgentConnectionSection } from './connection'
import { AgentMemorySection } from './memory-access'

export function AgentSetup() {
  const agent = useAgentState()
  // Node 只给出"最近一次操作没有做成的原因"：说在用户刚操作过的那一节里。
  const [changesBackend, setChangesBackend] = useState(false)
  if (!agent) return null
  return (
    <>
      <AgentConnectionSection agent={agent} problem={changesBackend ? undefined : agent.problem} onAct={() => setChangesBackend(false)} />
      {agent.enabled && agent.settings ? (
        <>
          <AgentBackendSection agent={agent} settings={agent.settings} problem={changesBackend ? agent.problem : undefined} onAct={() => setChangesBackend(true)} />
          <AgentMemorySection agent={agent} settings={agent.settings} />
        </>
      ) : null}
    </>
  )
}
