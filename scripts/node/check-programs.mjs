#!/usr/bin/env node
//
// 检查要分发的 amai-hub、amai-mcp 与 amai-agent：是正式构建、版本与应用一致，并且真的能一起工作。macOS 与 Windows 通用，由各自的
// verify 脚本调用，也可以单独运行：
//
//   scripts/node/check-programs.mjs <程序所在的目录> <版本号>
//
// 在临时目录里启动 amai-hub（本机通道用临时的 socket 或管道，凭据存文件，不监听网络，不做备份，不运行记忆生成），依次：
//   - `Hello` 握手：协议版本与这个应用兼容，报告的版本号相同；
//   - amai-mcp 经它完成 MCP 的初始化，列出只读的工具（amai-mcp → amai-hub mcp → Hub）；
//   - 请它正常退出。
// amai-agent 在的时候也启动它（同样在临时目录里，不装执行层、不登记后台服务）：答得出它的设置，然后正常退出。
// 不读写本机任何真实的 Hub 与数据。每一项打印一行，有一项不对就以非零状态退出。
//
import { spawn, spawnSync } from 'node:child_process'
import { randomBytes } from 'node:crypto'
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import http from 'node:http'
import { createServer } from 'node:net'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { createInterface } from 'node:readline'

import { fail, finish, ok, sleep } from './report.mjs'

const [directory, version] = process.argv.slice(2)
if (!directory || !version) {
  console.error('usage: check-programs.mjs <directory with the programs> <version>')
  process.exit(2)
}
const windows = process.platform === 'win32'
const suffix = windows ? '.exe' : ''
const hub = join(directory, `amai-hub${suffix}`)
const mcp = join(directory, `amai-mcp${suffix}`)
const agent = join(directory, `amai-agent${suffix}`)

// macOS 的 socket 路径最长 104 字节，用户的临时目录太深。
const work = mkdtempSync(join(windows ? tmpdir() : '/tmp', 'amai-check-'))
const data = join(work, 'data')
const endpoint = windows ? `\\\\.\\pipe\\amai-check-${randomBytes(8).toString('hex')}` : join(work, 'h.sock')
const environment = {
  ...Object.fromEntries(Object.entries(process.env).filter(([name]) => !name.startsWith('AMAI_'))),
  AMAI_HUB_SECRETS: 'file',
  AMAI_HUB_BACKUP_DIR: 'off',
  AMAI_HUB_DATA_DIR: data,
  AMAI_HUB_SOCKET: endpoint,
  AMAI_HUB_LAUNCH: 'external',
}

try {
  checkBuild()
  await checkTogether()
  if (existsSync(agent)) await checkAgent()
} catch (error) {
  fail(String(error?.message ?? error))
} finally {
  rmSync(work, { recursive: true, force: true, maxRetries: 10, retryDelay: 200 })
}
finish()

function checkBuild() {
  const reported = spawnSync(hub, ['version'], { encoding: 'utf8' }).stdout ?? ''
  const first = reported.split(/\r?\n/)[0]
  if (reported.includes('test build')) fail(`amai-hub is a test build: ${reported.trim()}`)
  else if (first === `amai-hub ${version}`) ok(`amai-hub ${version} (production build)`)
  else fail(`amai-hub reports "${first}", expected amai-hub ${version}`)

  // 测试控制服务能绕过访问控制直接写内容，绝不能分发。构建标签要有 Go 才能读，三个字符串在哪里都能查。
  const program = readFileSync(hub)
  const listed = spawnSync('go', ['version', '-m', hub], { encoding: 'utf8' }).stdout ?? ''
  const marks = ['TestControlService', 'internal/testcontrol', 'AMAI_ADOPT_KILL_AT'].filter((mark) => program.includes(mark))
  if (marks.length > 0 || /-tags=.*(amai_testcontrol|amai_faultinject)/.test(listed)) fail('amai-hub contains test-only code')
  else ok('amai-hub has no test control service or fault injection')
}

async function checkTogether() {
  writeFileSync(join(work, 'host.toml'), '')
  const configuration = ['--config', join(work, 'host.toml'), '--data-dir', data, '--socket', endpoint]
  const running = spawn(hub, ['serve', ...configuration, '--listen', 'off', '--memory-generation=off'], {
    env: environment, stdio: ['ignore', 'ignore', 'pipe'], windowsHide: true,
  })
  let log = ''
  running.stderr.on('data', (chunk) => (log += chunk))
  const exited = new Promise((resolve) => running.on('exit', (code, signal) => resolve(code ?? signal)))
  const lastLines = () => log.trim().split('\n').slice(-3).join(' ')
  try {
    // 刚复制到新位置的程序第一次运行时，系统的扫描可能让启动慢几秒。
    for (let waited = 0; waited < 300 && !existsSync(join(data, 'host.json')) && running.exitCode === null; waited += 1) await sleep(100)
    const hello = await call('/amai.v1.SessionService/Hello', {
      protocolVersion: 1, minHostProtocolVersion: 1, clientName: 'check-programs', platform: windows ? 'windows' : 'macos',
    }).catch((error) => ({ error: error.message }))
    if (hello.protocolVersion >= 1 && (hello.minClientProtocolVersion ?? 0) <= 1 && hello.hostVersion === version) {
      ok(`amai-hub handshake (protocol compatible, version ${version})`)
    } else fail(`amai-hub handshake failed: ${JSON.stringify(hello)} (${lastLines()})`)

    const token = join(work, 'check.token')
    const issued = spawnSync(hub, ['mcp-token', 'issue', '--client', 'check', '--out', token], { env: environment, encoding: 'utf8' })
    if (issued.status === 0) await checkMcp(token)
    else fail(`amai-hub mcp-token failed: ${issued.stderr?.trim()}`)
  } finally {
    // Windows 上没有 SIGTERM：经本机通道请它退出。
    if (windows) spawnSync(hub, ['stop', ...configuration], { env: environment })
    else running.kill('SIGTERM')
    const code = await Promise.race([exited, sleep(30_000).then(() => 'still running after 30 s')])
    if (code === 0) ok('amai-hub stopped cleanly when asked')
    else {
      running.kill('SIGKILL')
      fail(`amai-hub did not stop cleanly: ${code} (${lastLines()})`)
    }
  }
}

function call(path, message) {
  return new Promise((resolve, reject) => {
    const request = http.request(
      { socketPath: endpoint, path, method: 'POST', timeout: 5000, headers: { 'Content-Type': 'application/json', 'Amai-Protocol-Version': '1' } },
      (response) => {
        let body = ''
        response.on('data', (chunk) => (body += chunk))
        response.on('end', () => {
          try {
            resolve(JSON.parse(body))
          } catch {
            reject(new Error(`HTTP ${response.statusCode}: ${body.slice(0, 200)}`))
          }
        })
      },
    )
    request.on('timeout', () => request.destroy(new Error('timed out')))
    request.on('error', reject)
    request.end(JSON.stringify(message))
  })
}

async function checkMcp(token) {
  const program = spawn(mcp, ['--client', 'check', '--token-file', token, '--hub-binary', hub], {
    env: environment, stdio: ['pipe', 'pipe', 'pipe'], windowsHide: true,
  })
  let complaint = ''
  program.stderr.on('data', (chunk) => (complaint += chunk))
  const waiting = new Map()
  createInterface({ input: program.stdout }).on('line', (line) => {
    const message = JSON.parse(line)
    waiting.get(message.id)?.(message.result)
  })
  const send = (message) => program.stdin.write(`${JSON.stringify({ jsonrpc: '2.0', ...message })}\n`)
  const ask = (id, method, params) => {
    const answer = new Promise((resolve) => waiting.set(id, resolve))
    send({ id, method, params })
    return Promise.race([answer, sleep(30_000).then(() => Promise.reject(new Error(`no answer to ${method}: ${complaint.trim()}`)))])
  }
  try {
    const { serverInfo } = await ask(1, 'initialize', {
      protocolVersion: '2025-06-18', capabilities: {}, clientInfo: { name: 'check', version: '1' },
    })
    send({ method: 'notifications/initialized' })
    const { tools } = await ask(2, 'tools/list', {})
    const names = tools.map(({ name }) => name)
    const expected = ['search_memory', 'get_timeline', 'get_memory', 'get_evidence', 'search_observations', 'get_observation']
    const missing = expected.filter((name) => !names.includes(name))
    if (serverInfo.name === 'amai' && serverInfo.version === version && missing.length === 0) {
      ok(`amai-mcp → Hub handshake, ${names.length} read-only tools, version ${version}`)
    } else fail(`amai-mcp: ${JSON.stringify(serverInfo)}, missing tools: ${missing.join(', ') || 'none'}`)
  } catch (error) {
    fail(`amai-mcp: ${error.message}`)
  } finally {
    program.stdin.end()
    await Promise.race([new Promise((resolve) => program.on('exit', resolve)), sleep(5000).then(() => program.kill('SIGKILL'))])
  }
}

async function checkAgent() {
  const version = spawnSync(agent, ['--version'], { encoding: 'utf8' }).stdout?.trim().split(' ').at(-1)
  const home = join(work, 'agent')
  mkdirSync(home)
  const port = await freePort()
  writeFileSync(join(home, 'config.toml'), `[server]\nlisten = "127.0.0.1:${port}"\n`)
  const running = spawn(agent, ['--home', home, 'serve'], { env: { ...environment, HOME: work }, stdio: ['ignore', 'ignore', 'pipe'] })
  let log = ''
  running.stderr.on('data', (chunk) => (log += chunk))
  const exited = new Promise((resolve) => running.on('exit', (code, signal) => resolve(code ?? signal)))
  const settings = async () => {
    // 刚启动时还没有令牌，或者还不认得它。
    const token = readFileSync(join(home, 'credentials/api-token'), 'utf8').trim()
    const response = await fetch(`http://127.0.0.1:${port}/v1/settings`, { headers: { Authorization: `Bearer ${token}` } })
    return response.ok ? response.json() : undefined
  }
  let answer
  for (let waited = 0; waited < 300 && !answer && running.exitCode === null; waited += 1) {
    answer = await settings().catch(() => undefined)
    if (!answer) await sleep(100)
  }
  if (version && answer?.version === version) ok(`amai-agent ${version} answers`)
  else fail(`amai-agent ${version ?? '?'} did not answer: ${JSON.stringify(answer)} (${log.trim().split('\n').at(-1)})`)
  running.kill('SIGTERM')
  const code = await Promise.race([exited, sleep(30_000).then(() => 'still running after 30 s')])
  if (code === 0) ok('amai-agent stopped cleanly when asked')
  else {
    running.kill('SIGKILL')
    fail(`amai-agent did not stop cleanly: ${code}`)
  }
}

function freePort() {
  return new Promise((resolve, reject) => {
    const server = createServer().on('error', reject)
    server.listen(0, '127.0.0.1', () => {
      const { port } = server.address()
      server.close(() => resolve(port))
    })
  })
}
