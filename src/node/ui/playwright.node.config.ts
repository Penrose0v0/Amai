import { defineConfig, devices } from '@playwright/test'

const viewport = { width: 1180, height: 780 }

/**
 * 界面、真的 Node 与真的 Hub 一起走一遍（`npm run e2e:node`）。屏幕是合成的，数据在临时目录里，不碰用户的任何东西。
 *
 * 需要两个编好的程序：`AMAI_NODE_PROBE`（`cargo build -p amai-node-probe`）与 `AMAI_HUB_BIN`（amai-hub）。助手的测试另外需要真的
 * Amai Agent 与它的模拟执行层，没有给出时跳过（e2e-node/agent.ts）。在 Windows 上用系统里的 Edge，不必另外下载浏览器。
 */
export default defineConfig({
  testDir: 'e2e-node',
  forbidOnly: !!process.env.CI,
  reporter: 'list',
  // 每个测试各启动一个 Node 与一个 Hub，系统第一次识别文字时要加载模型。
  timeout: 120_000,
  expect: { timeout: 10_000 },
  workers: 2,
  projects:
    process.platform === 'win32'
      ? // WebView2 与系统里的 Edge 是同一个内核。
        [{ name: 'edge', use: { ...devices['Desktop Edge'], channel: 'msedge', viewport } }]
      : [
          { name: 'chromium', use: { ...devices['Desktop Chrome'], viewport } },
          { name: 'webkit', use: { ...devices['Desktop Safari'], viewport } },
        ],
})
