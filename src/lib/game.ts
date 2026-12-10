import type { Payload, Profile } from './api'

export type Slot = 1 | 2
export type Mode = 'room' | 'random'
export type Phase = 'setup' | 'playing'
export type Finished = 'finished' | 'not_started' | 'void'
export type Player = {
  slot: Slot
  nameEn: string
  nameJa: string
  rating?: number
  attempts?: number
  ready?: boolean
  digits?: string
  solved?: boolean
}
export type Guess = {
  turnNo: number; slot: Slot; attemptNo: number; digits: string; hits: number; blows: number
}
export type Participation = {
  state: Phase | 'waiting_room' | 'waiting_random' | 'wait_ended' | 'none'
  id?: string
  mode?: Mode
  role?: 'player' | 'spectator'
  waitId?: string
  matchId?: string
  deadlineAt?: string
  phaseStartedAt?: string
  version?: number
  historyTail?: number
  turnNo?: number
  turnSlot?: Slot
  finalTurn?: boolean
  status?: 'checking'
  changesBlocked?: boolean
  code?: string
  mySecret?: string
  players?: Player[]
  spectators?: number
  endReason?: string
}
export type Rematch = {
  status: 'open' | 'started' | 'expired' | 'closed' | 'full' | 'unavailable'
  deadlineAt?: string
  mySlot?: Slot
  firstWants?: boolean
  secondWants?: boolean
  watchId?: string
  watchWants?: boolean
  watchStatus?: 'continued' | 'full'
  watchRetryCode?: string
  nextMatchId?: string
}
export type GameSnapshot = {
  participationGeneration: number
  serverTime: string
  participation: Participation
  lastResult?: { matchId: string; state: Finished }
  rematch?: Rematch
  subscriptionTopic?: string
}
export type GameProfile = Profile & GameSnapshot
export type MatchResult = {
  matchId: string
  state: Finished
  endReason?: string
  mode?: Mode
  players?: Player[]
  winnerSlot?: Slot | null
  historyTail?: number
  settlement?: {
    matches?: number; ratingDelta?: number; ratingBefore?: number; ratingAfter?: number
    becameOfficial?: boolean; best?: ('streak' | 'rating' | 'attempts')[]
  } | null
  rematch?: Rematch
}
export type PlayCommand = 'set_secret' | 'submit_guess' | 'cancel_setup' | 'forfeit'
export type PendingPlay = {
  name: PlayCommand
  matchId: string
  operationId: string
  bindingGeneration: number
  participationGeneration: number
  phase: Phase
  turnNo?: number
  digits?: string
  confirmed?: true
}
export type Draft = { input: string; mode: 'digits' | 'memo'; marks: Record<string, 1 | 2> }
type Clock = { serverTime: string; deadlineAt: string; receivedAt: number }

export const keypad = ['1', '2', '3', '4', '5', '6', '7', '8', '9', 'clear', '0', 'delete']

export function emptyDraft(): Draft { return { input: '', mode: 'digits', marks: {} } }

export function validDigits(input: string, size = 3) {
  return input.length === size && /^[0-9]*$/.test(input) && new Set(input).size === size
}

export function editDraft(draft: Draft, key: string): Draft {
  if (draft.mode === 'memo') {
    if (key === 'clear') return { ...draft, marks: {} }
    if (!/^[0-9]$/.test(key)) return draft
    const marks = { ...draft.marks }
    if (marks[key] === 2) delete marks[key]
    else marks[key] = marks[key] === 1 ? 2 : 1
    return { ...draft, marks }
  }
  if (key === 'clear') return { ...draft, input: '' }
  if (key === 'delete') return { ...draft, input: draft.input.slice(0, -1) }
  const input = draft.input + key
  if (input.length <= 3 && validDigits(input, input.length)) return { ...draft, input }
  return draft
}

export function randomDigits(random = Math.random) {
  const digits = [...'0123456789']
  return Array.from({ length: 3 }, () => digits.splice(Math.min(digits.length - 1, Math.floor(random() * digits.length)), 1)[0]).join('')
}

export function gameKey(key: string, dialog: boolean, editing: boolean) {
  if (dialog || editing) return null
  if (/^[0-9]$/.test(key)) return key
  if (key === 'Enter') return 'submit'
  if (key === 'Backspace') return 'delete'
  return null
}

export function readDraft(raw: string | null, scope: string): Draft {
  try {
    const value = raw ? JSON.parse(raw) : null
    const draft = value?.draft as Draft | undefined
    if (value?.scope === scope && draft && typeof draft.input === 'string'
      && draft.input.length <= 3 && validDigits(draft.input, draft.input.length)
      && ['digits', 'memo'].includes(draft.mode) && draft.marks && typeof draft.marks === 'object') {
      const marks = Object.fromEntries(Object.entries(draft.marks).filter(([key, mark]) => /^[0-9]$/.test(key) && (mark === 1 || mark === 2)))
      return { ...draft, marks }
    }
  } catch { /* Ignore unreadable tab state. */ }
  return emptyDraft()
}

export function clockReading(clock: Clock, now: number) {
  const remaining = Date.parse(clock.deadlineAt) - Date.parse(clock.serverTime) - Math.max(0, now - clock.receivedAt)
  const seconds = Math.max(0, Math.ceil(remaining / 1000))
  const tone = seconds === 0 ? 'checking' : seconds <= 10 ? 'urgent' : seconds <= 30 ? 'warning' : 'normal'
  const text = [Math.floor(seconds / 60), seconds % 60].map(value => String(value).padStart(2, '0')).join(':')
  return { seconds, tone, text }
}

export function alignedHistory(rows: Guess[], left: Slot) {
  const aligned: [Guess?, Guess?][] = []
  for (const row of rows) {
    const pair = aligned[row.attemptNo - 1] ??= [undefined, undefined]
    pair[row.slot === left ? 0 : 1] = row
  }
  return aligned
}

export function historyFollows(top: number, viewport: number, total: number) {
  return total - viewport - top <= 28
}

export function acceptSnapshot(previous: GameSnapshot | undefined, next: GameSnapshot) {
  if (!previous) return true
  if (previous.participationGeneration !== next.participationGeneration) {
    return next.participationGeneration > previous.participationGeneration
  }
  const a = previous.participation
  const b = next.participation
  if ((a.matchId ?? a.waitId) === (b.matchId ?? b.waitId) && (b.version ?? 0) < (a.version ?? 0)) return false
  return Date.parse(next.serverTime) >= Date.parse(previous.serverTime)
}

export function mergeHistory(previous: Guess[], next: Guess[]) {
  const turns = new Map(previous.map(row => [row.turnNo, row]))
  for (const row of next) if (!turns.has(row.turnNo)) turns.set(row.turnNo, row)
  return [...turns.values()].sort((a, b) => a.turnNo - b.turnNo)
}

export function playChangesBlocked(state: Participation) {
  return state.status === 'checking' && state.changesBlocked !== false
}

export function canResend(operation: PendingPlay, current: GameSnapshot, binding: number) {
  const state = current.participation
  if (state.matchId !== operation.matchId || state.state !== operation.phase || playChangesBlocked(state)
    || (state.deadlineAt && Date.parse(current.serverTime) >= Date.parse(state.deadlineAt))
    || operation.bindingGeneration !== binding || operation.participationGeneration !== current.participationGeneration) return false
  if (operation.name === 'submit_guess') return state.turnNo === operation.turnNo && (state.historyTail ?? 0) < operation.turnNo!
  if (operation.name === 'set_secret') return !state.mySecret && !!operation.digits
  return state.turnNo === operation.turnNo
}

export function playPayload(operation: PendingPlay): Payload {
  const { name, participationGeneration, turnNo, ...payload } = operation
  void participationGeneration
  return name === 'submit_guess' ? { ...payload, turnNo } : payload
}

export function pollDelay(subscribed: boolean, failures: number, random = Math.random) {
  if (subscribed) return 20_000
  const upper = Math.min(20_000, 7_500 * 2 ** Math.min(3, failures))
  return 5_000 + Math.floor((upper - 5_000) * random())
}

export function selectedMatch<T extends { matchId: string; spectators: number; spectatorLimit: number }>(matches: T[], id: string) {
  return matches.find(match => match.matchId === id && match.spectators < match.spectatorLimit)
}

export function resultDetails(result: MatchResult | undefined, spectator: boolean) {
  if (result?.state !== 'finished') return { historyTail: 0 }
  return { historyTail: result.historyTail ?? 0, ...(!spectator && result.settlement ? { settlement: result.settlement } : {}) }
}

export function resultActions(result: MatchResult, spectator: boolean) {
  const open = result.state !== 'void' && result.rematch?.status === 'open'
  return {
    nextRandom: !spectator && result.state !== 'void' && result.mode === 'random',
    rematch: !!open && !spectator && !!result.rematch?.mySlot,
    continueWatching: !!open && spectator && !!result.rematch?.watchId,
  }
}
