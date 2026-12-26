import { fileURLToPath, URL } from 'node:url'
import tailwindcss from '@tailwindcss/vite'
import react from '@vitejs/plugin-react'
import { loadEnv, type Plugin } from 'vite'
import { defineConfig } from 'vitest/config'

/** 每个窗口一个入口：打开设置时不必加载主窗口的代码，反过来也一样。 */
const windows = {
  main: 'index.html',
  settings: 'settings.html',
  onboarding: 'onboarding.html',
  assistant: 'assistant.html',
  pairing: 'pairing.html',
}

/**
 * 模拟数据与回环传输只用于开发：混进发布的包里，界面就可能在应用里显示合成的内容，也会白白变大。
 * 靠条件编译去掉，再在这里核对一遍，漏了就让构建失败。
 */
function forbidDevelopmentCode(): Plugin {
  return {
    name: 'amai:forbid-development-code',
    apply: 'build',
    generateBundle(_, bundle) {
      const leaked = Object.values(bundle)
        .flatMap((file) => (file.type === 'chunk' ? file.moduleIds : []))
        .filter((id) => /\/src\/(mock\/|lib\/backend\/loopback)/.test(id))
      if (leaked.length > 0) this.error(`development-only modules in a release build:\n${leaked.join('\n')}`)
    },
  }
}

/** KaTeX 的样式给每个字体列了三种格式。WKWebView 与 WebView2 都认 woff2，另外两种（约 780 KB）不放进安装包。 */
function onlyWoff2(): Plugin {
  return {
    name: 'amai:only-woff2',
    enforce: 'pre',
    transform: {
      filter: { id: /\/katex\/dist\/[^/]+\.css$/ },
      handler: (css) => css.replaceAll(/,\s*url\([^)]+\.(?:woff|ttf)\)\s*format\([^)]+\)/g, ''),
    },
  }
}

export default defineConfig(({ mode }) => {
  const development = loadEnv(mode, process.cwd()).VITE_DEV_BACKENDS === '1'
  return {
    plugins: [react(), tailwindcss(), onlyWoff2(), development ? null : forbidDevelopmentCode()],
    resolve: { alias: { '@': fileURLToPath(new URL('./src', import.meta.url)) } },
    // 应用里从自定义协议加载，路径以根开始。
    base: '/',
    clearScreen: false,
    // 端口固定：连接真的 Node 时要把来源告诉它（`amai-node-probe serve --origin http://localhost:5173`）。
    server: { port: 5173, strictPort: true },
    // 几个工作目录同时跑浏览器测试时各用各的端口，见 README。
    preview: { port: Number(process.env.AMAI_UI_PORT ?? 5179), strictPort: true },
    build: {
      outDir: development ? 'dist-dev' : 'dist',
      // macOS 15 的 WKWebView（Safari 18）与常青的 WebView2。
      target: ['safari18', 'chrome130'],
      modulePreload: { polyfill: false },
      // 图标等小文件不内联成 data: 地址，内容安全策略可以更严。
      assetsInlineLimit: 0,
      rolldownOptions: { input: windows },
    },
    test: {
      environment: 'jsdom',
      include: ['src/**/*.test.{ts,tsx}'],
      setupFiles: ['src/test/setup.ts'],
      // 整个窗口的测试要一两秒，机器忙的时候会慢好几倍。
      testTimeout: 20_000,
      restoreMocks: true,
      env: { TZ: 'Asia/Tokyo' },
    },
  }
})
