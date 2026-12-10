import { defineConfig, loadEnv } from 'vite'

export default defineConfig(({ command, isPreview, mode }) => {
  const env = loadEnv(mode, process.cwd())
  const endpoint = env.VITE_SUPABASE_URL && new URL(env.VITE_SUPABASE_URL)
  const hosts = endpoint ? [endpoint.origin, endpoint.origin.replace(/^http/, 'ws')] : []
  const turnstile = 'https://challenges.cloudflare.com'
  return {
    base: command === 'build' || isPreview ? '/hit-and-blow-source/' : '/',
    oxc: { jsx: { runtime: 'automatic' } },
    server: { port: 5173, strictPort: true },
    plugins: [{
      name: 'app-content-security-policy',
      transformIndexHtml: {
        order: 'pre',
        handler() {
          if (command !== 'build') return []
          return [{
            tag: 'meta', injectTo: 'head-prepend',
            attrs: {
              'http-equiv': 'Content-Security-Policy',
              content: [
                "default-src 'none'", "base-uri 'none'", "form-action 'none'", "object-src 'none'",
                `script-src 'self' ${turnstile}`, `frame-src ${turnstile}`,
                "style-src 'self' 'unsafe-inline'", "img-src 'self' data:",
                `connect-src 'self' ${hosts.join(' ')}`,
              ].join('; '),
            },
          }]
        },
      },
    }],
  }
})
