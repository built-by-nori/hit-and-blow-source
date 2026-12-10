import { useEffect, useState } from 'react'
import { checked, reasonOf } from '../lib/api'
import type { Mode } from '../lib/game'
import type { PersonalStats } from '../lib/rankings'
import { useSession } from './session'

export function useStats(mode: Mode) {
  const { account, api } = useSession()
  const scope = account?.profile.registered ? account.scope : undefined
  const generation = account?.profile.registered ? account.profile.bindingGeneration : undefined
  const key = scope && `${scope}/${mode}`
  const [response, setResponse] = useState<{ key: string; value?: PersonalStats; reason?: string }>()
  const [reload, setReload] = useState(0)
  useEffect(() => {
    if (!generation || !key) return
    const request = new AbortController()
    void api.rpc<'my_stats', PersonalStats>('my_stats', { bindingGeneration: generation, mode }, request.signal).then(reply => {
      if (!request.signal.aborted) setResponse({ key, value: checked(reply) })
    }).catch(error => {
      if (!request.signal.aborted) setResponse({ key, reason: reasonOf(error) })
    })
    return () => request.abort()
  }, [api, generation, key, mode, reload])
  return { data: response?.key === key ? response : undefined, retry: () => setReload(value => value + 1) }
}
