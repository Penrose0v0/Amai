import js from '@eslint/js'
import jsxA11y from 'eslint-plugin-jsx-a11y'
import reactHooks from 'eslint-plugin-react-hooks'
import { defineConfig, globalIgnores } from 'eslint/config'
import globals from 'globals'
import tseslint from 'typescript-eslint'

export default defineConfig([
  globalIgnores(['dist', 'dist-dev', 'src/gen', 'test-results', 'playwright-report']),
  {
    files: ['**/*.{ts,tsx}'],
    extends: [js.configs.recommended, tseslint.configs.recommendedTypeChecked],
    languageOptions: {
      parserOptions: { projectService: true, tsconfigRootDir: import.meta.dirname },
    },
    rules: {
      '@typescript-eslint/consistent-type-imports': ['error', { fixStyle: 'inline-type-imports' }],
      // 事件处理函数里直接写异步函数是 React 的常见写法；其他地方漏掉 await 仍然报错。
      '@typescript-eslint/no-misused-promises': ['error', { checksVoidReturn: { attributes: false } }],
      '@typescript-eslint/no-unused-vars': ['error', { argsIgnorePattern: '^_', varsIgnorePattern: '^_' }],
      '@typescript-eslint/restrict-template-expressions': ['error', { allowNumber: true }],
    },
  },
  {
    files: ['src/**/*.{ts,tsx}'],
    extends: [reactHooks.configs.flat.recommended, jsxA11y.flatConfigs.recommended],
    languageOptions: { globals: globals.browser },
    rules: {
      // 网页视图里只有应用自己的页面：外部内容一律不当作 HTML，链接一律经 Node 交给系统浏览器。
      'no-restricted-syntax': [
        'error',
        { selector: "JSXAttribute[name.name='dangerouslySetInnerHTML']", message: '不插入 HTML：Markdown 用 react 节点渲染。' },
        { selector: "JSXOpeningElement[name.name='a']", message: '链接用 components/external-link：在网页视图里直接跳转会离开应用。' },
      ],
      'no-restricted-globals': [
        'error',
        { name: 'fetch', message: '数据经 lib/rpc 取：直接 fetch 在应用里没有权限，也绕过了统一的错误与取消。' },
      ],
      // 输入框打开时把焦点放进去是桌面应用的惯例（对话框、搜索）。
      'jsx-a11y/no-autofocus': 'off',
    },
  },
  {
    files: ['src/lib/backend/**', 'src/mock/**', 'src/test/**', '**/*.test.{ts,tsx}'],
    rules: { 'no-restricted-globals': 'off' },
  },
  {
    // 模拟数据里的服务实现按契约写成异步，很多并不需要等待。
    files: ['src/mock/**', '**/*.test.{ts,tsx}'],
    rules: { '@typescript-eslint/require-await': 'off' },
  },
  {
    files: ['*.config.ts', 'e2e/**', 'e2e-node/**'],
    languageOptions: { globals: globals.node },
  },
  { files: ['**/*.js'], extends: [js.configs.recommended], languageOptions: { globals: globals.node } },
])
