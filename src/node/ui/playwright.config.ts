import { defineConfig, devices } from '@playwright/test'

/**
 * 在浏览器里对模拟数据走一遍，Chromium（WebView2 的内核）与 WebKit（WKWebView 的内核）各一次。
 * 页面是开发构建（带模拟数据），由 Vite 提供；浏览器装在哪里由 PLAYWRIGHT_BROWSERS_PATH 决定。
 */
const viewport = { width: 1180, height: 780 }
const origin = `http://127.0.0.1:${process.env.AMAI_UI_PORT ?? 5179}`

export default defineConfig({
  testDir: 'e2e',
  forbidOnly: !!process.env.CI,
  reporter: 'list',
  use: {
    baseURL: origin,
    timezoneId: 'Asia/Tokyo',
  },
  projects: [
    { name: 'chromium', use: { ...devices['Desktop Chrome'], viewport } },
    { name: 'webkit', use: { ...devices['Desktop Safari'], viewport } },
  ],
  webServer: {
    command: 'npm run build:dev && npm run preview -- --mode development --host 127.0.0.1',
    url: `${origin}/index.html`,
    // 端口上已有的服务可能是另一个工作目录的旧构建，不接着用：宁可报端口被占。
    reuseExistingServer: false,
  },
})
