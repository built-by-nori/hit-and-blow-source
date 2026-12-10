import { describe, expect, it, vi } from 'vitest'
import {
  acceptSnapshot, alignedHistory, canResend, clockReading, editDraft, emptyDraft, gameKey,
  historyFollows, mergeHistory, pollDelay, randomDigits, readDraft, resultActions, resultDetails,
  selectedMatch, type GameSnapshot, type Guess, type PendingPlay,
} from './game'

const clock = { serverTime: '2026-12-07T00:00:00Z', deadlineAt: '2026-12-07T00:01:30Z', receivedAt: 0 }
const playing: GameSnapshot = {
  participationGeneration: 3, serverTime: clock.serverTime,
  participation: { state: 'playing', id: 'participation', matchId: 'match', version: 5, turnNo: 4, historyTail: 3, role: 'player' },
}
const operation: PendingPlay = { name: 'submit_guess', matchId: 'match', operationId: 'op', bindingGeneration: 1,
  participationGeneration: 3, phase: 'playing', turnNo: 4, digits: '012' }
const guess = (turnNo: number, slot: 1 | 2, attemptNo: number): Guess => ({ turnNo, slot, attemptNo, digits: '012', hits: 1, blows: 2 })

describe('T11 対戦・観戦・通信', () => {
  it('VT-01 先頭0、重複・4桁目の拒否、削除と全消去', () => {
    let draft = [...'01123'].reduce((value, key) => editDraft(value, key), emptyDraft())
    expect(draft.input).toBe('012')
    draft = editDraft(draft, 'delete')
    expect(draft.input).toBe('01')
    expect(editDraft(draft, 'clear').input).toBe('')
  })
  it('VT-02 乱数の両端で重複しない3桁の候補', () => {
    expect(randomDigits(() => 0)).toBe('012')
    expect(randomDigits(() => 0.99999)).toBe('987')
  })
  it('VT-03 メモの循環、消去、入力維持', () => {
    const start = { ...emptyDraft(), input: '012', mode: 'memo' as const }
    const one = editDraft(start, '0')
    const two = editDraft(one, '0')
    expect([one.marks[0], two.marks[0], editDraft(two, '0').marks[0]]).toEqual([1, 2, undefined])
    expect(editDraft(two, 'delete')).toEqual(two)
    expect(editDraft(two, 'clear')).toEqual(start)
  })
  it('VT-04 通常の入力、ダイアログ、修飾キーとゲーム操作を分離', () => {
    expect(gameKey('0', false, false)).toBe('0')
    expect(gameKey('Backspace', false, false)).toBe('delete')
    expect(gameKey('Enter', false, false)).toBe('submit')
    expect(gameKey('Enter', true, false)).toBeNull()
    expect(gameKey('2', false, true)).toBeNull()
    expect(gameKey('２', false, false)).toBeNull()
  })
  it('VT-05 長い履歴を推理回数別に揃え、過去閲覧時は移動しない', () => {
    const rows = Array.from({ length: 203 }, (_, index) => guess(index + 1, index % 2 ? 2 : 1, Math.floor(index / 2) + 1))
    const layout = alignedHistory(rows, 2)
    expect(layout).toHaveLength(102)
    expect(layout[0]).toEqual([rows[1], rows[0]])
    expect(layout.at(-1)).toEqual([undefined, rows.at(-1)])
    expect(historyFollows(900, 300, 1200)).toBe(true)
    expect(historyFollows(300, 300, 1200)).toBe(false)
  })
  it('VT-06 絶対期限と単調時計で色・秒数・0秒表示を計算', () => {
    vi.useFakeTimers()
    try {
      expect(clockReading(clock, 0)).toEqual({ seconds: 90, tone: 'normal', text: '01:30' })
      vi.setSystemTime(new Date('2030-01-01'))
      expect([31, 30, 11, 10, 1, 0].map(seconds => clockReading(clock, (90 - seconds) * 1000).tone))
        .toEqual(['normal', 'warning', 'warning', 'urgent', 'urgent', 'checking'])
    } finally { vi.useRealTimers() }
  })
  it('VT-07 受理が不明な操作は確定済み状態を確認するまで再送しない', () => {
    expect(canResend(operation, { ...playing, participation: { ...playing.participation, status: 'checking' } }, 1)).toBe(false)
    expect(canResend(operation, playing, 1)).toBe(true)
  })
  it('VT-08 同じ手番だけに限定し、古い版と重複履歴を捨てる', () => {
    expect(canResend(operation, { ...playing, participation: { ...playing.participation, turnNo: 5 } }, 1)).toBe(false)
    expect(canResend(operation, playing, 2)).toBe(false)
    expect(acceptSnapshot(playing, { ...playing, participation: { ...playing.participation, version: 4 } })).toBe(false)
    expect(mergeHistory([guess(1, 1, 1)], [guess(2, 2, 1), guess(1, 1, 1)])).toEqual([guess(1, 1, 1), guess(2, 2, 1)])
  })
  it('VT-09 終端を採用し、旧参加世代の返却を拒否', () => {
    const ended: GameSnapshot = { ...playing, participationGeneration: 4, participation: { state: 'none' }, lastResult: { matchId: 'match', state: 'finished' } }
    expect(acceptSnapshot(playing, ended)).toBe(true)
    expect(acceptSnapshot(ended, playing)).toBe(false)
  })
  it('VT-10 定期取得20秒、購読不能時5〜20秒に分散', () => {
    expect(pollDelay(true, 0, () => 0)).toBe(20000)
    expect(pollDelay(false, 0, () => 0)).toBe(5000)
    expect(pollDelay(false, 12, () => 1)).toBe(20000)
  })
  it('VT-11 公開試合の並び・空席の変化でも選択IDを維持', () => {
    const matches = [{ matchId: 'B', spectators: 5, spectatorLimit: 5 }, { matchId: 'A', spectators: 0, spectatorLimit: 5 }]
    expect(selectedMatch(matches, 'A')).toEqual(matches[1])
    expect(selectedMatch(matches, 'B')).toBeUndefined()
    expect(selectedMatch(matches, 'C')).toBeUndefined()
  })
  it('VT-12 終端区分・役割による履歴と本人戦績の投影', () => {
    expect(resultDetails({ matchId: 'm', state: 'not_started', historyTail: 2 }, true)).toEqual({ historyTail: 0 })
    expect(resultDetails({ matchId: 'm', state: 'void', historyTail: 2 }, false)).toEqual({ historyTail: 0 })
    expect(resultDetails({ matchId: 'm', state: 'finished', historyTail: 2, settlement: { best: ['rating'] } }, true)).toEqual({ historyTail: 2 })
    expect(resultDetails(undefined, false)).toEqual({ historyTail: 0 })
  })
  it('VT-13 再対戦・新規ランダム対戦を結果区分と受付に従って案内', () => {
    expect(resultActions({ matchId: 'm', state: 'not_started', mode: 'random' }, false).nextRandom).toBe(true)
    expect(resultActions({ matchId: 'm', state: 'void', mode: 'random' }, false).nextRandom).toBe(false)
    expect(resultActions({ matchId: 'm', state: 'finished', mode: 'room', rematch: { status: 'open', mySlot: 2 } }, false).rematch).toBe(true)
  })
  it('VT-14 本人・試合・フェーズが同じタブの下書きだけを復元', () => {
    const raw = JSON.stringify({ scope: 'a:1/match/playing', draft: { ...emptyDraft(), input: '012' } })
    expect(readDraft(raw, 'a:1/match/playing').input).toBe('012')
    expect(readDraft(raw, 'a:2/match/playing').input).toBe('')
    expect(readDraft(raw, 'a:1/next/playing').input).toBe('')
    expect(readDraft(raw, 'a:1/match/setup').input).toBe('')
    expect(readDraft(null, 'a:1/match/setup')).toEqual(emptyDraft())
  })
})
