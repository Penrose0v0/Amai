//
// 检查脚本共用的输出：每一步一行"→"，每一项一行"✓"或"✗"；最后看有几项不对。
//
let failures = 0

export const step = (text) => console.log(`→ ${text}`)
export const ok = (text) => console.log(`  ✓ ${text}`)
export function fail(text) {
  failures += 1
  console.log(`  ✗ ${text}`)
}
export const check = (holds, text, found = '') => (holds ? ok(text) : fail(`${text}${found === '' ? '' : `: ${found}`}`))
export const same = (text, found, expected) => check(JSON.stringify(found) === JSON.stringify(expected), text, `${JSON.stringify(found)}, expected ${JSON.stringify(expected)}`)

export const sleep = (milliseconds) => new Promise((resolve) => setTimeout(resolve, milliseconds))

/** 等到成立，或者到了时限；返回最后成立没有。 */
export async function until(holds, limit = 20_000) {
  for (const deadline = Date.now() + limit; Date.now() < deadline; await sleep(200)) if (await holds()) return true
  return Boolean(await holds())
}

/** 打印结论并退出；有一项不对时状态不是零。 */
export function finish(success = '') {
  if (failures > 0) console.log(`✗ ${failures} check(s) failed`)
  else if (success) console.log(`✓ ${success}`)
  process.exit(failures > 0 ? 1 : 0)
}
