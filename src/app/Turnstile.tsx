import { useEffect, useRef } from 'react'

type Widget = {
  render: (root: HTMLElement, settings: Record<string, unknown>) => string
  remove: (id: string) => void
}

declare global { interface Window { turnstile?: Widget } }

let script: Promise<Widget> | undefined
function loadWidget() {
  if (window.turnstile) return Promise.resolve(window.turnstile)
  script ??= new Promise<Widget>((resolve, reject) => {
    const node = document.createElement('script')
    node.src = 'https://challenges.cloudflare.com/turnstile/v0/api.js?render=explicit'
    node.async = true
    node.onload = () => window.turnstile ? resolve(window.turnstile) : reject()
    node.onerror = () => { node.remove(); script = undefined; reject() }
    document.head.append(node)
  })
  return script
}

export function Turnstile({ siteKey, token, failure }: {
  siteKey: string; token: (value: string) => void; failure: () => void
}) {
  const root = useRef<HTMLDivElement>(null)
  useEffect(() => {
    let active = true
    let remove: (() => void) | undefined
    void loadWidget().then(widget => {
      if (!active || !root.current) return
      const id = widget.render(root.current, {
        sitekey: siteKey, size: 'flexible', theme: 'light', callback: token,
        'expired-callback': () => token(''), 'error-callback': failure,
      })
      remove = () => widget.remove(id)
    }).catch(() => { if (active) failure() })
    return () => { active = false; remove?.() }
  }, [siteKey, token, failure])
  return <div ref={root} />
}
