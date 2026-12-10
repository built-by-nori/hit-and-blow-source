import { createContext, useCallback, useContext, useEffect, useRef, useState, type ReactNode } from 'react'
import { ApiError, checked, reasonOf, type Api, type Profile } from '../lib/api'
import { preference, selectLanguage, tabValue, type Language, type Translate } from '../lib/identity'
import { api as liveApi } from '../lib/supabase'
import { Dialog, Notice } from './ui'
import { Turnstile } from './Turnstile'

type Account = { subject: string; profile: Profile; scope: string }
type Session = {
  api: Api
  account: Account | null
  identityRevision: number
  isCurrentAccount: (scope: string) => boolean
  language: Language
  t: Translate
  changeLanguage: (language: Language) => void
  requireAccount: () => Promise<Account>
  clearAccount: (reason?: string) => void
  refreshAccount: () => Promise<Account>
  reason: string
}

const SessionContext = createContext<Session | null>(null)

export function useSession() {
  const value = useContext(SessionContext)
  if (!value) throw new Error('Missing session provider')
  return value
}

export function SessionProvider({ children, api = liveApi, initialLanguage,
  siteKey = import.meta.env.VITE_TURNSTILE_SITE_KEY?.trim() }: {
  children: ReactNode; api?: Api; initialLanguage?: Language; siteKey?: string
}) {
  const [language, setLanguage] = useState(() => initialLanguage ??
    selectLanguage(preference('language'), typeof navigator === 'undefined' ? [] : navigator.languages))
  const [account, setAccount] = useState<Account | null>(null)
  const [identityRevision, setIdentityRevision] = useState(0)
  const currentAccount = useRef<Account | null>(null)
  const [reason, setReason] = useState('')
  const subject = useRef<string | null>(null)
  const epoch = useRef(0)
  const pending = useRef<Promise<Account> | null>(null)
  const captcha = useRef<{ resolve: (value: string) => void; reject: (error: ApiError) => void } | null>(null)
  const [challenging, setChallenging] = useState(false)
  const [token, setToken] = useState('')
  const [captchaError, setCaptchaError] = useState('')
  const t: Translate = (ja, en) => language === 'ja' ? ja : en

  useEffect(() => {
    document.documentElement.lang = language
    document.title = language === 'ja' ? 'ヒット＆ブロー' : 'Bulls and Cows'
  }, [language])

  const clearAccount = useCallback((failure?: string) => {
    epoch.current += 1
    currentAccount.current = null
    setIdentityRevision(revision => revision + 1)
    if (failure) setReason(failure)
    tabValue('play-draft', null)
    if (subject.current) {
      const storedScope = tabValue('spectator-scope')
      if (storedScope) {
        tabValue('spectator:' + storedScope, null)
        tabValue('spectator-id:' + storedScope, null)
        tabValue('spectator-scope', null)
      }
    }
    setAccount(null)
  }, [])

  const load = useCallback(async (id: string) => {
    const generation = ++epoch.current
    const reply = await api.rpc<'bootstrap', Profile>('bootstrap').catch((error: unknown) => {
      if (generation === epoch.current && subject.current === id && reasonOf(error) === 'auth_required') clearAccount('auth_required')
      throw error
    })
    if (generation !== epoch.current || subject.current !== id) throw new ApiError('stale_binding')
    if (reply.reason === 'auth_required') clearAccount('auth_required')
    const profile = checked(reply)
    const value = { subject: id, profile, scope: `${id}:${profile.bindingGeneration}` }
    if (currentAccount.current && currentAccount.current.scope !== value.scope) clearAccount()
    currentAccount.current = value
    setReason('')
    setAccount(value)
    return value
  }, [api, clearAccount])

  const isCurrentAccount = useCallback((scope: string) => currentAccount.current?.scope === scope, [])

  useEffect(() => {
    let active = true
    let receivedAuthEvent = false
    const update = (id: string | null) => {
      if (!active) return
      if (id === subject.current) {
        if (!id && !pending.current) tabValue('play-draft', null)
        return
      }
      if (subject.current) {
        setReason('auth_required')
        clearAccount()
      }
      subject.current = id
      if (id && !pending.current) void load(id).catch(error => {
        if (active && subject.current === id && reasonOf(error) !== 'stale_binding') setReason(reasonOf(error))
      })
    }
    const remove = api.onSession(id => { receivedAuthEvent = true; update(id) })
    void api.session().then(id => {
      if (!receivedAuthEvent && !pending.current) update(id)
    }).catch(() => { if (active && !receivedAuthEvent) setReason('network') })
    return () => { active = false; remove() }
  }, [api, clearAccount, load])

  function finishCaptcha(value?: string) {
    if (value) captcha.current?.resolve(value)
    else captcha.current?.reject(new ApiError('dismissed'))
    captcha.current = null
    setChallenging(false)
    setToken('')
  }

  const captchaFailed = useCallback(() => setCaptchaError('network'), [])

  function requireAccount() {
    if (currentAccount.current?.subject === subject.current && currentAccount.current) return Promise.resolve(currentAccount.current)
    pending.current ??= (async () => {
      let id = await api.session()
      if (!id) {
        const solved = siteKey ? await new Promise<string>((resolve, reject) => {
          captcha.current = { resolve, reject }
          setCaptchaError('')
          setChallenging(true)
        }) : undefined
        id = await api.signIn(solved)
      }
      subject.current = id
      return load(id)
    })().finally(() => { pending.current = null })
    return pending.current
  }

  const refreshAccount = useCallback(async () => {
    const id = await api.session()
    if (!id) {
      clearAccount()
      setReason('auth_required')
      throw new ApiError('auth_required')
    }
    if (subject.current && subject.current !== id) clearAccount('auth_required')
    subject.current = id
    return load(id)
  }, [api, clearAccount, load])

  return <SessionContext.Provider value={{
    api, account, identityRevision, isCurrentAccount, language, t, reason, clearAccount, refreshAccount, requireAccount,
    changeLanguage: next => { preference('language', next); setLanguage(next) },
  }}>
    {children}
    {challenging && siteKey && <Dialog title={t('接続の確認', 'Verify your connection')} close={() => finishCaptcha()} t={t}>
      <Notice reason={captchaError} language={language} />
      <Turnstile siteKey={siteKey} token={setToken} failure={captchaFailed} />
      <button type="button" className="primary" disabled={!token} onClick={() => finishCaptcha(token)}>{t('続ける', 'Continue')}</button>
    </Dialog>}
  </SessionContext.Provider>
}
