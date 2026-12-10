import { checked, reasonOf, type Api } from './api'
import { tabValue } from './identity'
import {
  acceptSnapshot, canResend, clockReading, mergeHistory, playChangesBlocked, playPayload, pollDelay, readDraft,
  validDigits, type Draft, type GameSnapshot,
  type Guess, type MatchResult, type Participation, type PendingPlay,
} from './game'

type HistoryPage = { matchId: string; version: number; historyTail: number; rows: Guess[]; nextAfterTurn?: number }
export type GameView = {
  snapshot?: GameSnapshot
  active?: Participation
  result?: MatchResult
  checkingResult: boolean
  history: Guess[]
  receivedAt: number
  ready: boolean
  reason: string
  pending?: PendingPlay
  accepted?: { operationId: string; digits?: string }
  spectatorTarget?: { code?: string; matchId?: string }
}

export function initialView(): GameView {
  return { checkingResult: false, history: [], receivedAt: 0, ready: false, reason: '' }
}

export const draftKey = 'play-draft'

export function playScope(scope: string, state?: Participation) {
  if (state?.matchId && state.role === 'player' && (state.state === 'setup' || state.state === 'playing')) {
    return scope + '/' + state.matchId + '/' + state.state
  }
  return ''
}

function tabPlay(): { scope?: string; pending?: PendingPlay } {
  try { return JSON.parse(tabValue(draftKey) ?? 'null') ?? {} } catch { return {} }
}

export function savePlayDraft(scope: string, draft: Draft) {
  const record = tabPlay()
  const pending = record.scope === scope ? record.pending : undefined
  writePlay(scope, draft, pending)
}

function savePending(scope: string, pending?: PendingPlay) {
  writePlay(scope, readDraft(tabValue(draftKey), scope), pending)
}

function writePlay(scope: string, draft: Draft, pending?: PendingPlay) {
  if (pending?.name === 'set_secret') {
    draft = { ...draft, input: '' }
    pending = { ...pending, digits: undefined }
  }
  tabValue(draftKey, JSON.stringify({ scope, draft, pending }))
}

function restorePending(state: Participation, scope: string, snapshot: GameSnapshot, binding: number) {
  const record = tabPlay()
  const pending = record.pending
  if (!scope || record.scope !== scope || !pending || typeof pending.operationId !== 'string'
    || pending.matchId !== state.matchId || pending.phase !== state.state
    || pending.bindingGeneration !== binding || pending.participationGeneration !== snapshot.participationGeneration) return
  if (pending.phase === 'setup' && pending.name === 'cancel_setup' && pending.confirmed === true) return pending
  if (pending.phase === 'playing' && pending.name === 'forfeit' && pending.confirmed === true) return pending
  if (pending.phase === 'playing' && pending.name === 'submit_guess' && pending.digits && validDigits(pending.digits)) return pending
}

type SharedEvent = 'refresh' | 'connected' | 'disconnected' | 'status'

function sharedSubscription(api: Api, topic: string, start: (leader: boolean) => void,
  refresh: () => void, status: (up: boolean) => void) {
  if (typeof BroadcastChannel === 'undefined' || typeof navigator === 'undefined' || !navigator.locks) {
    start(true)
    const unsubscribe = api.subscribe(topic, refresh, status)
    return () => { start(false); unsubscribe() }
  }

  const abort = new AbortController()
  let bus: BroadcastChannel
  try { bus = new BroadcastChannel('hit-and-blow:' + topic) } catch {
    start(true)
    const unsubscribe = api.subscribe(topic, refresh, status)
    return () => { start(false); unsubscribe() }
  }
  let leader = false
  let ready = false
  let release: (() => void) | undefined
  let fallback: (() => void) | undefined
  const send = (event: SharedEvent) => bus.postMessage(event)
  bus.onmessage = ({ data }) => {
    if (data === 'refresh') refresh()
    else if (data === 'connected' || data === 'disconnected') status(data === 'connected')
    else if (data === 'status' && leader) send(ready ? 'connected' : 'disconnected')
  }
  send('status')
  void navigator.locks.request('hit-and-blow:' + topic, { signal: abort.signal }, async () => {
    if (abort.signal.aborted) return
    leader = true
    start(true)
    const unsubscribe = api.subscribe(topic, () => { refresh(); send('refresh') }, up => {
      if (abort.signal.aborted) return
      ready = up
      status(up)
      send(up ? 'connected' : 'disconnected')
    })
    await new Promise<void>(resolve => { release = resolve })
    unsubscribe()
  }).catch(() => {
    if (abort.signal.aborted) return
    start(true)
    fallback = api.subscribe(topic, refresh, status)
  })
  return () => {
    abort.abort()
    start(false)
    release?.()
    fallback?.()
    if (leader) send('disconnected')
    bus.close()
  }
}

export function getSpectatorConnection(scope: string, participationId: string) {
  return tabValue('spectator:' + scope) === participationId ? tabValue('spectator-id:' + scope) : null
}

export function putSpectatorConnection(scope: string, participationId: string, id: string) {
  tabValue('spectator-scope', scope)
  tabValue('spectator:' + scope, participationId)
  tabValue('spectator-id:' + scope, id)
}

export class GameConnection {
  private view = initialView()
  private stopped = false
  private requests = new AbortController()
  private historyRequest?: AbortController
  private inFlight?: Promise<void>
  private queued = false
  private subscribed = false
  private failures = 0
  private topic?: string
  private release?: () => void
  private poll?: ReturnType<typeof setTimeout>
  private heartbeat?: ReturnType<typeof setInterval>
  private heartbeatBusy = false
  private online = typeof navigator === 'undefined' || navigator.onLine
  private leader = false
  private matchId?: string
  private waitId?: string
  private previousResult?: string
  private catchUpMatch?: string
  private historyTarget?: string
  private operationInFlight = false
  private checkedStorage = false
  private participantConnection?: { id: string; value: string }

  constructor(
    private readonly api: Api,
    private readonly scope: string,
    private readonly bindingGeneration: number,
    private readonly target: string,
    private readonly resultRoute: boolean,
    private readonly update: (state: GameView) => void,
    private readonly authInvalid: (reason: string) => void,
  ) {}

  private emit(change: Partial<GameView>) {
    if (this.stopped) return
    this.view = { ...this.view, ...change }
    this.update(this.view)
  }

  private fail(reason: string) {
    this.emit({ ready: false, reason })
    if (reason === 'auth_required' || reason === 'stale_binding') {
      tabValue(draftKey, null)
      this.stop()
      this.authInvalid(reason)
    }
  }

  start() {
    this.emit({})
    window.addEventListener('online', this.onlineEvent)
    window.addEventListener('offline', this.offlineEvent)
    window.addEventListener('focus', this.foreground)
    document.addEventListener('visibilitychange', this.foreground)
    void this.refresh()
  }

  private foreground = () => {
    if (document.visibilityState === 'visible') {
      void this.refresh()
      void this.beat()
    }
  }

  private onlineEvent = () => {
    this.online = true
    void this.refresh()
    void this.beat()
  }
  private offlineEvent = () => { this.online = false; this.emit({ ready: false, reason: 'network' }) }

  stop() {
    this.stopped = true
    this.requests.abort()
    this.historyRequest?.abort()
    clearTimeout(this.poll)
    this.release?.()
    clearInterval(this.heartbeat)
    window.removeEventListener('online', this.onlineEvent)
    window.removeEventListener('offline', this.offlineEvent)
    window.removeEventListener('focus', this.foreground)
    document.removeEventListener('visibilitychange', this.foreground)
  }

  confirmState = () => {
    this.emit({ ready: false })
    return this.refresh()
  }

  refresh = (): Promise<void> => {
    if (this.stopped) return Promise.resolve()
    if (this.inFlight) { this.queued = true; return this.inFlight }
    clearTimeout(this.poll)
    this.inFlight = this.read().catch(error => {
      if (this.stopped) return
      this.failures += 1
      this.fail(reasonOf(error))
    }).finally(() => {
      this.inFlight = undefined
      if (this.stopped) return
      if (this.queued) {
        this.queued = false
        void this.refresh()
      } else if (this.view.active?.id || this.view.checkingResult || this.view.result?.rematch?.status === 'open' || this.catchUpMatch || !this.view.ready) {
        this.poll = setTimeout(this.refresh, pollDelay(this.subscribed, this.failures))
      }
    })
    return this.inFlight
  }

  private async read() {
    const snapshot = checked(await this.api.rpc<'get_participation', GameSnapshot>('get_participation', {
      bindingGeneration: this.bindingGeneration,
    }, this.requests.signal))
    if (this.stopped || !acceptSnapshot(this.view.snapshot, snapshot)) return
    const receivedAt = performance.now()
    const participant = snapshot.participation
    const active = !this.resultRoute && (participant.id === this.target || participant.matchId === this.target) ? participant : undefined
    if (active) {
      this.matchId = active.matchId ?? this.matchId
      this.waitId = active.waitId ?? this.waitId
      this.previousResult ??= snapshot.lastResult?.matchId
    }
    const end = snapshot.lastResult
    const spectatorTarget = active?.role === 'spectator'
      ? { code: active.code, matchId: active.matchId } : this.view.spectatorTarget
    const resultId = this.resultRoute ? this.target : !active ? (
      end && (end.matchId === this.matchId || end.matchId === this.target ||
        (this.waitId && !this.matchId && end.matchId !== this.previousResult)) ? end.matchId
        : spectatorTarget ? undefined : this.matchId
    ) : undefined
    const checkingResult = !!resultId
    if (!active && this.historyTarget !== resultId) this.resetHistory(resultId)
    if (!active && resultId && end?.matchId === resultId && end.state !== 'finished') this.resetHistory(resultId)
    const scope = playScope(this.scope, participant)
    const tab = tabPlay()
    if (tab.scope && tab.scope !== scope) tabValue(draftKey, null)
    if (scope && participant.state === 'setup' && participant.mySecret && tab.scope === scope) {
      // A different connection may have set the digits while this tab was away.
      savePlayDraft(scope, { ...readDraft(tabValue(draftKey), scope), input: '' })
    }
    if (!this.checkedStorage && active) {
      this.checkedStorage = true
      const pending = restorePending(active, scope, snapshot, this.bindingGeneration)
      if (pending) this.emit({ pending })
      else if (tab.scope === scope && tab.pending) savePending(scope)
    }
    this.emit({ snapshot, active, receivedAt, spectatorTarget, checkingResult: checkingResult && !this.view.result })
    this.failures = 0
    if (active) {
      this.historyFor(active.matchId, active.historyTail)
      this.setTopic(snapshot.subscriptionTopic)
    } else if (resultId) {
      const result = checked(await this.api.rpc<'get_result', MatchResult>('get_result', {
        bindingGeneration: this.bindingGeneration, matchId: resultId,
      }, this.requests.signal))
      if (this.stopped) return
      const next = result.rematch?.nextMatchId
      if (next && next !== participant.matchId) {
        if (this.catchUpMatch !== next) this.queued = true
        this.catchUpMatch = next
      } else {
        this.catchUpMatch = undefined
      }
      this.emit({ result, checkingResult: false })
      if (result.state === 'finished') this.historyFor(result.matchId, result.historyTail)
      else this.resetHistory(result.matchId)
      this.setTopic(snapshot.lastResult?.matchId === result.matchId && result.rematch?.status === 'open' ? snapshot.subscriptionTopic : undefined)
    } else {
      this.resetHistory()
      this.setTopic(undefined)
    }
    if (!this.stopped) {
      this.emit({ ready: this.online, reason: this.online ? '' : 'network' })
      await this.reconcile(snapshot)
    }
  }

  private resetHistory(matchId?: string) {
    this.historyRequest?.abort()
    this.historyRequest = undefined
    this.historyTarget = matchId
    if (this.view.history.length) this.emit({ history: [] })
  }

  private historyFor(matchId?: string, tail = 0) {
    if (matchId !== this.historyTarget) this.resetHistory(matchId)
    const after = this.view.history.at(-1)?.turnNo ?? 0
    if (!matchId || tail <= after || this.historyRequest) return
    const request = new AbortController()
    this.historyRequest = request
    const run = async () => {
      let cursor = after
      while (cursor < tail) {
        const page = checked(await this.api.rpc<'get_history', HistoryPage>('get_history', {
          bindingGeneration: this.bindingGeneration, matchId, afterTurn: cursor, throughTurn: tail,
        }, request.signal))
        if (this.stopped || request.signal.aborted || page.matchId !== this.historyTarget) return
        this.emit({ history: mergeHistory(this.view.history, page.rows) })
        if (page.nextAfterTurn === undefined || page.nextAfterTurn <= cursor) return
        cursor = page.nextAfterTurn
      }
    }
    void run().catch(error => {
      if (!request.signal.aborted && !this.stopped) {
        const reason = reasonOf(error)
        if (reason === 'forbidden') {
          this.resetHistory(matchId)
          this.emit({ ready: false, checkingResult: true })
          void this.refresh()
        } else { this.fail(reason) }
      }
    }).finally(() => { if (this.historyRequest === request) this.historyRequest = undefined })
  }

  private setTopic(topic?: string) {
    if (topic === this.topic) return
    this.release?.()
    this.subscribed = false
    this.topic = topic
    this.release = topic ? sharedSubscription(this.api, topic, lead => {
      this.leader = lead
      clearInterval(this.heartbeat)
      if (lead) {
        void this.beat()
        this.heartbeat = setInterval(() => { void this.beat() }, 5000)
      }
    }, () => { void this.refresh() }, up => {
      if (this.stopped) return
      this.subscribed = up
      if (!up) this.emit({ ready: false })
      void this.refresh()
    }) : undefined
  }

  private async beat() {
    const snapshot = this.view.snapshot
    const active = this.view.active?.role === 'spectator' ? this.view.active : undefined
    const offer = this.view.result?.rematch
    const id = active?.id ?? (offer?.status === 'open' ? offer.watchId : undefined)
    if (!id || !snapshot || this.heartbeatBusy || !this.online || !this.leader || this.stopped) return
    this.heartbeatBusy = true
    try {
      let value: string | null | undefined = this.participantConnection?.id === id ? this.participantConnection.value : getSpectatorConnection(this.scope, id)
      if (!value && (active || offer?.watchWants)) value = await this.attach(id, active)
      if (!value || !this.leader || this.stopped) return
      this.participantConnection = { id, value }
      const reply = await this.api.rpc('spectator_heartbeat', {
        bindingGeneration: this.bindingGeneration, participationId: id, connectionId: value,
      }, this.requests.signal)
      if (reply.reason === 'stale_state' && !this.stopped) {
        this.participantConnection = undefined
        tabValue('spectator:' + this.scope, null)
        tabValue('spectator-id:' + this.scope, null)
        void this.refresh()
      } else checked(reply)
    } catch (error) {
      if (!this.stopped) {
        this.fail(reasonOf(error))
        void this.refresh()
      }
    } finally {
      this.heartbeatBusy = false
    }
  }

  private async attach(id: string, active?: Participation) {
    const connectionId = crypto.randomUUID()
    const common = { bindingGeneration: this.bindingGeneration, operationId: crypto.randomUUID(), connectionId }
    if (active && this.view.snapshot) {
      const subject = active.code ? { code: active.code } : { matchId: active.matchId }
      checked(await this.api.rpc('join_spectator', {
        ...common, ...subject, participationGeneration: this.view.snapshot.participationGeneration,
      }, this.requests.signal))
    } else if (this.view.result) {
      checked(await this.api.rpc('set_watch_continuation', { ...common, matchId: this.view.result.matchId, wants: true }, this.requests.signal))
    } else return
    if (!this.stopped && this.leader) putSpectatorConnection(this.scope, id, connectionId)
    return connectionId
  }

  canChange(expected: Participation, generation: number) {
    const { active, snapshot, ready, pending, receivedAt } = this.view
    if (this.stopped || !ready || pending || !active || !snapshot || snapshot.participationGeneration !== generation
      || active.id !== expected.id || active.state !== expected.state || active.role !== expected.role
      || active.waitId !== expected.waitId || active.matchId !== expected.matchId || playChangesBlocked(active)) return false
    return !active.deadlineAt || clockReading({
      deadlineAt: active.deadlineAt, serverTime: snapshot.serverTime, receivedAt,
    }, performance.now()).seconds > 0
  }

  async send(operation: PendingPlay) {
    const { snapshot, active } = this.view
    if (this.operationInFlight || !snapshot || !active || !this.canChange(active, operation.participationGeneration)
      || !canResend(operation, snapshot, this.bindingGeneration)) return
    savePending(playScope(this.scope, active), operation)
    this.emit({ pending: operation })
    await this.deliver(operation)
    void this.refresh()
  }

  private async reconcile(snapshot: GameSnapshot) {
    const pending = this.view.pending
    if (!pending || this.operationInFlight || !this.view.ready) return
    const state = snapshot.participation
    if (canResend(pending, snapshot, this.bindingGeneration)) {
      await this.deliver(pending)
      if (!this.view.pending) this.queued = true
      return
    }
    const samePhase = state.matchId === pending.matchId && state.state === pending.phase
      && snapshot.participationGeneration === pending.participationGeneration
    if (samePhase && state.status === 'checking' && (playChangesBlocked(state) ||
      (state.deadlineAt && Date.parse(snapshot.serverTime) >= Date.parse(state.deadlineAt)))) return
    let accepted = pending.name === 'set_secret' && samePhase && !!state.mySecret
    if (pending.name === 'submit_guess' && state.matchId === pending.matchId
      && pending.turnNo && (state.historyTail ?? 0) >= pending.turnNo) {
      const cached = this.view.history.find(row => row.turnNo === pending.turnNo)
      const page = cached ? undefined : checked(await this.api.rpc<'get_history', HistoryPage>('get_history', {
        bindingGeneration: this.bindingGeneration, matchId: pending.matchId,
        afterTurn: pending.turnNo - 1, throughTurn: pending.turnNo,
      }, this.requests.signal))
      accepted = (cached ?? page?.rows[0])?.digits === pending.digits
    }
    this.clearPending(pending)
    this.emit({ ...(accepted ? { accepted: { operationId: pending.operationId, digits: pending.digits } } : {}) })
  }

  private clearPending(operation: PendingPlay) {
    const scope = this.scope + '/' + operation.matchId + '/' + operation.phase
    const record = tabPlay()
    if (record.scope === scope && record.pending?.operationId === operation.operationId) savePending(scope)
    this.emit({ pending: undefined })
  }

  private async deliver(operation: PendingPlay) {
    this.operationInFlight = true
    try {
      const response = await this.api.rpc(operation.name, playPayload(operation), this.requests.signal)
      if (this.stopped) return
      checked(response)
      this.clearPending(operation)
      this.emit({ accepted: { operationId: operation.operationId, digits: operation.digits }, ready: false })
    } catch (error) {
      if (this.stopped) return
      const reason = reasonOf(error)
      if (reason !== 'network' && reason !== 'unavailable') this.clearPending(operation)
      this.fail(reason)
    } finally {
      this.operationInFlight = false
    }
  }
}
