// 外壳的演示页：不用界面的代码，只照约定经桥使用假的 Node（src/demo/fake.rs）。检查（src/demo/check.rs）也用这里的函数。

const { invoke, transformCallback } = window.__TAURI_INTERNALS__
const NODE = 'amai.node.v1.NodeService'
const ASSISTANT = 'amai.node.v1.AssistantService'
const isMac = navigator.userAgent.includes('Mac')

// MARK: 极小的 protobuf：按字段号读写，够演示用

const encoder = new TextEncoder()
const decoder = new TextDecoder()

function varint(value) {
  const bytes = []
  for (let rest = BigInt(value); ; ) {
    const low = Number(rest & 0x7fn)
    rest >>= 7n
    bytes.push(rest ? low | 0x80 : low)
    if (!rest) return bytes
  }
}

/** `encode([[1, '文字'], [2, true], [3, 7]])`。 */
function encode(fields) {
  const parts = []
  for (const [number, value] of fields) {
    if (typeof value === 'string' || value instanceof Uint8Array) {
      const bytes = typeof value === 'string' ? encoder.encode(value) : value
      parts.push(varint((number << 3) | 2), varint(bytes.length), bytes)
    } else {
      parts.push(varint(number << 3), varint(value))
    }
  }
  const message = new Uint8Array(parts.reduce((length, part) => length + part.length, 0))
  let at = 0
  for (const part of parts) {
    message.set(part, at)
    at += part.length
  }
  return message
}

/** 字段号到值的对应：变长整数是数字，其余是字节。同一字段出现几次时取最后一次。 */
function decode(bytes) {
  const fields = {}
  let at = 0
  const number = () => {
    let value = 0n
    for (let shift = 0n; ; shift += 7n) {
      const byte = bytes[at++]
      value |= BigInt(byte & 0x7f) << shift
      if (byte < 0x80) return Number(value)
    }
  }
  while (at < bytes.length) {
    const key = number()
    const wire = key & 7
    if (wire === 0) {
      fields[key >> 3] = number()
      continue
    }
    const length = wire === 2 ? number() : wire === 1 ? 8 : 4
    fields[key >> 3] = bytes.subarray(at, at + length)
    at += length
  }
  return fields
}

const text = (bytes) => decoder.decode(bytes ?? new Uint8Array())
const nested = (bytes) => decode(bytes ?? new Uint8Array())

// MARK: 桥

let lastId = 0

function parse(frame) {
  const length = new DataView(frame).getUint32(0, true)
  const head = JSON.parse(text(new Uint8Array(frame, 4, length)))
  return { ...head, body: new Uint8Array(frame, 4 + length) }
}

function headers(path, contentType, extra) {
  const id = `demo-${++lastId}`
  return { 'x-amai-path': `/${path}`, 'x-amai-headers': JSON.stringify({ 'content-type': contentType }), 'x-amai-id': id, ...extra }
}

/** 单次调用。返回响应的字段；失败时抛出。 */
async function call(path, fields = []) {
  const response = parse(await invoke('node_call', encode(fields), { headers: headers(path, 'application/proto') }))
  if (response.status !== 200) throw new Error(`${response.status} ${text(response.body)}`)
  return decode(response.body)
}

/** 流式调用。每条消息交给 `receive`；`signal` 取消。流正常结束时返回。 */
function stream(path, fields, receive, signal) {
  return new Promise((resolve, reject) => {
    const waiting = new Map()
    let expected = 0
    let hasHead = false
    let buffered = new Uint8Array()
    const read = (chunk) => {
      const joined = new Uint8Array(buffered.length + chunk.length)
      joined.set(buffered)
      joined.set(chunk, buffered.length)
      let at = 0
      while (joined.length - at >= 5) {
        const length = new DataView(joined.buffer, at + 1).getUint32(0)
        if (joined.length - at - 5 < length) break
        const body = joined.subarray(at + 5, at + 5 + length)
        at += 5 + length
        if (!(joined[at - 5 - length] & 2)) {
          receive(decode(body))
          continue
        }
        const { error } = JSON.parse(text(body))
        if (error) reject(new Error(`${error.code} ${error.message}`))
      }
      buffered = joined.slice(at)
    }
    // 外壳按顺序编号，大的消息走另一条路，可能后到。
    const callback = transformCallback((message) => {
      if ('end' in message) return
      waiting.set(message.index, new Uint8Array(message.message))
      for (; waiting.has(expected); expected++) {
        const chunk = waiting.get(expected)
        waiting.delete(expected)
        if (!hasHead) hasHead = true
        else if (chunk.length === 0) resolve()
        else read(chunk)
      }
    })
    const given = headers(path, 'application/connect+proto', { 'x-amai-channel': `__CHANNEL__:${callback}` })
    signal?.addEventListener('abort', () => {
      invoke('node_cancel', { id: given['x-amai-id'] })
      reject(new Error('aborted'))
    })
    const message = encode(fields)
    const body = new Uint8Array(5 + message.length)
    new DataView(body.buffer).setUint32(1, message.length)
    body.set(message, 5)
    invoke('node_call', body, { headers: given }).catch((error) => reject(new Error(String(error))))
  })
}

/** 画面的地址。WebView2 把自定义的协议换成 http 的子域名。 */
const imageUrl = (id) => `${isMac ? 'amai-image://localhost' : 'http://amai-image.localhost'}/${id}?max_height=64`

/** 提一个问题，直到回答完成；每次变化把到目前为止的回答交给 `receive`。 */
async function ask(question, receive, signal) {
  const answered = stream(`${ASSISTANT}/WatchConversation`, [], ({ 2: exchange }) => receive(text(nested(exchange)[3])), signal)
  await Promise.all([answered, call(`${ASSISTANT}/Ask`, [[1, question]])])
}

window.demo = { NODE, ASSISTANT, invoke, call, stream, ask, nested, text, imageUrl }

// MARK: 页面

const $ = (selector) => document.querySelector(selector)

function follow(path, fields, receive) {
  stream(path, fields, receive).catch((error) => console.error(path, error))
}

const pages = {
  main() {
    const states = ['', 'Recording', 'Paused', 'No permission', 'Failing']
    let state = 0
    follow(`${NODE}/WatchStatus`, [], ({ 1: status }) => {
      state = nested(nested(status)[1])[1] ?? 0
      $('#status').textContent = states[state]
    })
    follow(`${NODE}/WatchNavigation`, [[1, 1]], () => {
      $('#visits').textContent = String(Number($('#visits').textContent) + 1)
    })
    $('#toggle').onclick = () => call(`${NODE}/SetRecording`, [[1, state !== 1]])
    for (const id of ['a', 'b', 'c', 'missing']) {
      const image = new Image(64, 64)
      image.src = imageUrl(id)
      image.alt = id
      $('#images').append(image)
    }
  },

  settings() {
    follow(`${NODE}/WatchNavigation`, [[1, 2]], ({ 4: page }) => {
      $('#page').textContent = String(page ?? 0)
    })
    const show = ({ 1: preferences }) => {
      const { 2: locale, 3: login, 4: hotKey, 6: unavailable } = nested(preferences)
      $('#locale').value = { 'zh-Hans': '2', en: '3', ja: '4' }[text(locale)]
      $('#login').checked = login === 2
      $('#hot-key').textContent = text(nested(hotKey)[2]) + (unavailable ? ' (in use by another app)' : '')
    }
    const update = (field, value) => call(`${NODE}/UpdatePreferences`, [[field, value]]).then(show)
    call(`${NODE}/GetPreferences`).then(show)
    $('#locale').onchange = (event) => update(1, Number(event.target.value))
    $('#login').onchange = (event) => update(2, event.target.checked)
  },

  onboarding() {
    $('#finish').onclick = () => call(`${NODE}/FinishOnboarding`)
  },

  async pairing() {
    const { 1: request } = await call('amai.v1.PairingService/ListPairingRequests')
    const { 1: id, 2: name } = nested(request)
    $('#device').textContent = text(name)
    $('#allow').onclick = async () => {
      const { 1: code } = await call('amai.v1.PairingService/ApprovePairingRequest', [[1, text(id)]])
      $('#device').textContent = text(code)
    }
    $('#deny').onclick = () => call('amai.v1.PairingService/DenyPairingRequest', [[1, text(id)]])
  },

  assistant() {
    const [log, field] = [$('#log'), $('#question')]
    const say = (who) => {
      const line = document.createElement('p')
      line.className = who
      log.append(line)
      return line
    }
    const send = () => {
      const question = field.value.trim()
      if (!question) return
      field.value = ''
      say('user').textContent = question
      const answer = say('amai')
      ask(question, (text) => {
        answer.textContent = text
        log.scrollTop = log.scrollHeight
      }).catch((error) => console.error('ask', error))
    }
    // 输入法里确认候选的回车不是发送。WebKit 先结束组字、再送来这个回车：那时 isComposing 已经是假，只有 keyCode 是 229。
    field.onkeydown = (event) => {
      if (event.key !== 'Enter' || event.shiftKey || event.isComposing || event.keyCode === 229) return
      event.preventDefault()
      send()
    }
    window.onkeydown = (event) => {
      if (event.key === 'Escape' && !event.isComposing && event.keyCode !== 229) call(`${ASSISTANT}/ClosePanel`)
    }
    $('#close').onclick = () => call(`${ASSISTANT}/ClosePanel`)
    $('#pin').onchange = (event) => call(`${ASSISTANT}/SetPanelOptions`, [[1, event.target.checked]])
    follow(`${ASSISTANT}/WatchPanel`, [], ({ 1: state }) => {
      const { 1: visible, 4: focus, 5: pinned } = nested(state)
      $('#focus').textContent = text(nested(focus)[2])
      $('#pin').checked = Boolean(pinned)
      if (visible) field.focus()
    })
  },
}

document.documentElement.classList.add(isMac ? 'mac' : 'windows')
Promise.resolve(pages[document.documentElement.dataset.window]()).catch((error) => console.error(error))
document.documentElement.dataset.ready = 'true'
