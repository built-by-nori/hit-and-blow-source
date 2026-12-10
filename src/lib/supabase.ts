import { createClient } from '@supabase/supabase-js'
import { ApiError, type Api, type Payload, type Result, type RpcName } from './api'
import type { Database } from './database.types'

const url = import.meta.env.VITE_SUPABASE_URL?.trim()
const key = import.meta.env.VITE_SUPABASE_PUBLISHABLE_KEY?.trim()

const supabase = url && key ? createClient<Database, 'api'>(url, key, {
  db: { schema: 'api' },
  auth: { storageKey: `hit-and-blow:${import.meta.env.BASE_URL}:auth` },
  global: { fetch: (input, init) => fetch(input, { ...init, cache: 'no-store' }) },
}) : undefined

export const api: Api = {
  async rpc<N extends RpcName, T extends object = Result>(name: N, payload?: Payload, signal?: AbortSignal) {
    if (!supabase) throw new ApiError('unavailable')
    const params = payload === undefined ? undefined : { payload }
    const request = supabase.rpc(name, params as Database['api']['Functions'][N]['Args'])
    const { data, error, status } = await (signal ? request.abortSignal(signal) : request)
    if (error || !data || typeof data !== 'object') {
      throw new ApiError(status === 401 || status === 403 ? 'auth_required' : status >= 500 ? 'unavailable' : 'network')
    }
    return data as T & Result
  },
  async session() {
    const result = await supabase?.auth.getSession()
    return result?.data.session?.user.id ?? null
  },
  async signIn(captchaToken) {
    if (!supabase) throw new ApiError('unavailable')
    const { data, error } = await supabase.auth.signInAnonymously({ options: { captchaToken } })
    if (error || !data.user) throw new ApiError(error?.status === 429 ? 'rate_limited' : 'network')
    return data.user.id
  },
  onSession(callback) {
    const subscription = supabase?.auth.onAuthStateChange((_event, session) => callback(session?.user.id ?? null))
    return () => subscription?.data.subscription.unsubscribe()
  },
  subscribe(topic, refresh, connected) {
    if (!supabase) return () => undefined
    const channel = supabase.channel(topic, { config: { private: true } })
      .on('broadcast', { event: 'refresh' }, refresh)
      .subscribe(status => connected(status === 'SUBSCRIBED'))
    return () => { void supabase.removeChannel(channel) }
  },
}
