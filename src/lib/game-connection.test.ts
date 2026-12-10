import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { ApiError, type Api } from './api'
import { GameConnection, initialView } from './game-connection'
import type { GameSnapshot, Guess, PendingPlay } from './game'

const time = '2026-12-07T00:00:00.000Z'
const row: Guess = { turnNo: 1, slot: 1, attemptNo: 1, digits: '012', hits: 1, blows: 1 }

const fixture = (): GameSnapshot => ({
  participationGeneration: 2,
  serverTime: time,
  subscriptionTopic: 'binding-topic',
  participation: {
    id: 'participant', state: 'playing', matchId: 'target', role: 'player',
    turnNo: 1, turnSlot: 1, version: 1, historyTail: 0, deadlineAt: '2026-12-07T00:01:30.000Z',
  },
})

let stop: () => void
beforeEach(() => {
  vi.stubGlobal('window', new EventTarget())
  vi.stubGlobal('document', Object.assign(new EventTarget(), { visibilityState: 'visible' }))
  vi.stubGlobal('navigator', { onLine: true })
  vi.useFakeTimers()
})
afterEach(() => {
  stop?.()
  vi.useRealTimers()
  vi.unstubAllGlobals()
})

function create(resultRoute = false) {
  let state = initialView()
  let snapshot = fixture()
  let notify = () => { throw new Error('Missing refresh callback') }
  let status: (ready: boolean) => void = () => { throw new Error('Missing status callback') }
  const unsubscribe = vi.fn()
  const fallback = async (name: string): Promise<unknown> => {
    if (name === 'get_participation') return { ...snapshot, reason: 'ok' }
    if (name === 'get_history') return { reason: 'ok', matchId: 'target', rows: [row] }
    return { reason: 'ok' }
  }
  const rpc = vi.fn(fallback)
  const subscribe = vi.fn((_topic, down, up) => {
    notify = down
    status = up
    return unsubscribe
  })
  const invalid = vi.fn()
  const api = { rpc, subscribe } as unknown as Api
  const connection = new GameConnection(api, 'identity:1', 1, 'target', resultRoute, view => { state = view }, invalid)
  stop = () => connection.stop()
  return {
    connection, rpc, subscribe, unsubscribe, invalid, fallback, status: (ready: boolean) => status(ready), notify: () => notify(),
    snapshot: (next: GameSnapshot) => { snapshot = next }, view: () => state,
  }
}

describe('T11 通信境界', () => {
  it('VT-07 VT-08 更新を確認し、同じID・入力の未受理操作だけを一度再送する', async () => {
    const { connection, rpc, fallback, view, snapshot } = create()
    const pending: PendingPlay = {
      name: 'submit_guess', operationId: 'operation', bindingGeneration: 1, participationGeneration: 2,
      phase: 'playing', matchId: 'target', turnNo: 1, digits: '012',
    }
    let attempts = 0
    rpc.mockImplementation(async name => {
      if (name !== 'submit_guess') return fallback(name)
      if (++attempts === 1) throw new ApiError('network')
      const current = fixture()
      snapshot({ ...current, participation: { ...current.participation, version: 2, historyTail: 1, turnNo: 2 } })
      return { reason: 'ok', version: 1 }
    })
    connection.start()
    await vi.waitFor(() => expect(view().ready).toBe(true))
    await Promise.all([connection.send(pending), connection.send(pending)])
    await vi.waitFor(() => expect(view().history).toEqual([row]))
    expect(rpc.mock.calls.filter(([name]) => name === 'submit_guess')).toHaveLength(2)
    const calls = rpc.mock.calls as unknown as [string, unknown][]
    expect(calls.filter(([name]) => name === 'submit_guess')[0][1]).toEqual(calls.filter(([name]) => name === 'submit_guess')[1][1])
    expect(view().snapshot?.participation.version).toBe(2)
    expect(view().pending).toBeUndefined()
  })

  it('VT-09 VT-10 20秒の補完、再接続と購読解除', async () => {
    const { connection, rpc, status, subscribe, unsubscribe, view } = create()
    connection.start()
    await vi.waitFor(() => expect(view().ready).toBe(true))
    expect(subscribe).toHaveBeenCalledWith('binding-topic', expect.any(Function), expect.any(Function))
    status(true)
    await vi.advanceTimersByTimeAsync(0)
    const count = () => rpc.mock.calls.filter(([name]) => name === 'get_participation').length
    const initial = count()
    await vi.advanceTimersByTimeAsync(19999)
    expect(count()).toBe(initial)
    await vi.advanceTimersByTimeAsync(1)
    expect(count()).toBe(initial + 1)
    window.dispatchEvent(new Event('offline'))
    expect(view().ready).toBe(false)
    expect(view().snapshot?.participation.turnNo).toBe(1)
    window.dispatchEvent(new Event('online'))
    await vi.waitFor(() => expect(view().ready).toBe(true))
    connection.stop()
    expect(unsubscribe).toHaveBeenCalledOnce()
    const ended = count()
    await vi.advanceTimersByTimeAsync(25000)
    expect(count()).toBe(ended)
  })

  it('VT-12 非公開の終端を確認後に遅延履歴を破棄する', async () => {
    const { connection, rpc, snapshot, fallback, view, unsubscribe } = create()
    const current = fixture()
    snapshot({ ...current, participation: { ...current.participation, role: 'spectator', historyTail: 1 } })
    let delayed: ((result: unknown) => void) | undefined
    rpc.mockImplementation(name => {
      if (name === 'get_history') return new Promise(resolve => { delayed = resolve })
      if (name === 'get_result') return Promise.resolve({ reason: 'ok', matchId: 'target', state: 'void', endReason: 'system_failure' })
      return fallback(name)
    })
    connection.start()
    await vi.waitFor(() => expect(delayed).toBeTypeOf('function'))
    snapshot({ ...current, participationGeneration: 3, participation: { state: 'none' }, lastResult: { matchId: 'target', state: 'void' } })
    await connection.refresh()
    expect(view().result?.state).toBe('void')
    delayed?.({ matchId: 'target', rows: [row] })
    await vi.advanceTimersByTimeAsync(0)
    expect(view().history).toEqual([])
    expect(unsubscribe).toHaveBeenCalledOnce()
  })

  it('VT-13 状態と結果の取得の間に再対戦が成立しても新しい参加を取得する', async () => {
    const { connection, rpc, snapshot, fallback, view } = create(true)
    const previous = fixture()
    snapshot({ ...previous, participationGeneration: 3, participation: { state: 'none' }, lastResult: { matchId: 'target', state: 'finished' } })
    rpc.mockImplementation(name => {
      if (name !== 'get_result') return fallback(name)
      snapshot({ ...previous, participationGeneration: 4, participation: { state: 'setup', id: 'next-participant', matchId: 'next', role: 'spectator' } })
      return Promise.resolve({ reason: 'ok', matchId: 'target', state: 'finished', rematch: { status: 'started', nextMatchId: 'next' } })
    })
    connection.start()
    await vi.waitFor(() => expect(view().snapshot?.participation.matchId).toBe('next'))
  })

  it('VT-15 認証失効・binding変更を機に旧購読を終了する', async () => {
    const { connection, rpc, invalid, unsubscribe, view } = create()
    connection.start()
    await vi.waitFor(() => expect(view().ready).toBe(true))
    rpc.mockResolvedValueOnce({ reason: 'stale_binding' })
    await connection.refresh()
    expect(view().ready).toBe(false)
    expect(invalid).toHaveBeenCalledWith('stale_binding')
    expect(unsubscribe).toHaveBeenCalledOnce()
  })
})

it('VT-10 同一タブ群で購読と5秒ハートビートを共有し、主タブの終了後に引き継ぐ', async () => {
  class Bus {
    static channels: Bus[] = []
    onmessage?: (event: { data: unknown }) => void
    constructor(private readonly name: string) { Bus.channels.push(this) }
    postMessage(data: unknown) {
      for (const channel of Bus.channels) {
        if (channel !== this && channel.name === this.name) channel.onmessage?.({ data })
      }
    }
    close() { Bus.channels = Bus.channels.filter(channel => channel !== this) }
  }
  let lease = Promise.resolve()
  vi.stubGlobal('BroadcastChannel', Bus)
  vi.stubGlobal('navigator', { onLine: true, locks: {
    request: (key: string, options: { signal: AbortSignal }, run: () => Promise<void>) => {
      expect(key).toBe('hit-and-blow:binding-topic')
      lease = lease.then(() => options.signal.aborted ? undefined : run())
      return lease
    },
  } })
  const current = fixture()
  const viewer: GameSnapshot = { ...current, participation: { ...current.participation, role: 'spectator' } }
  const first = create()
  const second = create()
  first.snapshot(viewer)
  second.snapshot(viewer)
  stop = () => { first.connection.stop(); second.connection.stop() }
  first.connection.start()
  second.connection.start()
  await vi.waitFor(() => expect(first.subscribe).toHaveBeenCalledOnce())
  await vi.advanceTimersByTimeAsync(5000)
  const beats = (rpc: typeof first.rpc) => rpc.mock.calls.filter(([name]) => name === 'spectator_heartbeat')
  expect(beats(first.rpc)).toHaveLength(2)
  expect(beats(second.rpc)).toHaveLength(0)
  expect(second.subscribe).not.toHaveBeenCalled()
  first.connection.stop()
  await vi.waitFor(() => expect(second.subscribe).toHaveBeenCalledOnce())
  await vi.advanceTimersByTimeAsync(5000)
  expect(beats(first.rpc)).toHaveLength(2)
  expect(beats(second.rpc)).toHaveLength(2)
  second.connection.stop()
  await vi.advanceTimersByTimeAsync(10000)
  expect(beats(second.rpc)).toHaveLength(2)
})
