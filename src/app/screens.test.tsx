// @vitest-environment happy-dom
import { act, useState, type ReactNode } from 'react'
import { createRoot, type Root } from 'react-dom/client'
import { MemoryRouter } from 'react-router'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import type { Api, Payload, Profile } from '../lib/api'
import { emptyDraft } from '../lib/game'
import { tabValue } from '../lib/identity'
import { App } from './App'
import { Pad } from './GameUI'
import { AccountPage } from './Rankings'
import { SessionProvider, useSession } from './session'

const noAccount: Profile = { registered: false, bindingGeneration: 1, participationGeneration: 1, hasRecoveryKey: false }
const registered: Profile = { ...noAccount, registered: true, publicUserId: 'BrightFox100', nameJa: '明るいキツネ100' }
const htmlText = '<strong data-synthetic="true">Plain text</strong>'

let host: HTMLDivElement
let root: Root
beforeEach(() => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true)
  localStorage.clear()
  sessionStorage.clear()
  host = document.createElement('div')
  document.body.append(host)
  root = createRoot(host)
})
afterEach(async () => {
  await act(async () => root.unmount())
  host.remove()
  vi.useRealTimers()
  vi.unstubAllGlobals()
})

function stub(profile: Profile | null, respond: (name: string, payload?: Payload) => unknown = () => ({ reason: 'ok' })) {
  const session = vi.fn(async (): Promise<string | null> => profile ? 'existing-session' : null)
  const signIn = vi.fn(async () => 'new-session')
  const subscribe = vi.fn(() => () => undefined)
  const rpc = vi.fn(async (name: string, payload?: Payload) => {
    if (name === 'bootstrap' && profile) return { reason: 'ok', ...profile }
    return respond(name, payload)
  })
  const onSession = vi.fn<(update: (id: string | null) => void) => () => void>(() => () => undefined)
  return { api: { session, signIn, onSession, subscribe, rpc } as Api, session, signIn, onSession, subscribe, rpc }
}

async function mount(element: ReactNode, path = '/') {
  await act(async () => root.render(<MemoryRouter initialEntries={[path]}>{element}</MemoryRouter>))
}

function find<T extends HTMLElement>(selector: string, label: string) {
  const item = Array.from(host.querySelectorAll<T>(selector)).find(node => node.textContent?.trim() === label)
  if (!item) throw new Error('Missing UI element: ' + label)
  return item
}

async function click(selector: string, label: string) {
  await act(async () => find(selector, label).click())
}

describe('画面とRPCの接続', () => {
  it('VT-16 VT-18 公開トップ・遊び方・ランキング、日英切替、用途別招待で新規Authを起動しない', async () => {
    const { api, signIn, subscribe, rpc } = stub(null, name => name === 'public_rankings'
      ? { reason: 'ok', category: 'official_elo', version: 'v1', rows: [] } : { reason: 'ok' })
    await mount(<App api={api} initialLanguage="en" />)
    await click('a', 'How to play')
    expect(host.textContent).toContain('Each turn lasts 90 seconds.')
    expect(host.textContent).toContain('01202112')
    await click('button', 'JP')
    expect(host.textContent).toContain('勝敗と最終手番')
    expect(document.documentElement.lang).toBe('ja')
    expect(localStorage.getItem('hit-and-blow:language')).toBe('ja')
    await act(async () => host.querySelector<HTMLElement>('.brand')!.click())
    await click('a', 'ランキング')
    expect(rpc).toHaveBeenCalledWith('public_rankings', { category: 'official_elo' }, expect.anything())
    expect(signIn).not.toHaveBeenCalled()
    expect(subscribe).not.toHaveBeenCalled()
  })

  it('VT-16 異なる用途の招待で参加を勝手に始めない', async () => {
    const { api, signIn, rpc } = stub(null)
    await mount(<App key="play" api={api} initialLanguage="en" />, '/rooms/AB3X7K/play')
    expect(host.textContent).toContain('Room match invitation')
    expect(host.textContent).toContain('AB3X7K')
    expect(find<HTMLButtonElement>('button', 'Play').disabled).toBe(false)
    await click('button', 'JP')
    expect(find<HTMLButtonElement>('button', '対戦する').disabled).toBe(false)
    await act(async () => root.render(<MemoryRouter key="watch" initialEntries={['/rooms/AB3X7K/watch']}><App api={api} initialLanguage="en" /></MemoryRouter>))
    expect(find<HTMLButtonElement>('button', 'Spectate').disabled).toBe(false)
    await click('button', 'JP')
    expect(find<HTMLButtonElement>('button', '観戦する').disabled).toBe(false)
    expect(signIn).not.toHaveBeenCalled()
    expect(rpc).not.toHaveBeenCalled()
  })

  it('VT-17 VT-27 登録候補・個別選択・再確認・競合・安全な辞書描画', async () => {
    const preview = vi.fn((payload?: Payload) => ({
      reason: 'ok', ...payload, nameJa: htmlText, publicUserId: 'BrightFox100', candidateId: 'candidate',
    }))
    let attempts = 0
    const { api, rpc } = stub(noAccount, (name, payload) => {
      if (name === 'name_dictionary') return {
        version: 1, prohibitedPairs: [], words: [
          { category: 'adjective', id: 'bright', word: 'Bright', ja: htmlText },
          { category: 'animal', id: 'fox', word: 'Fox', ja: 'キツネ' },
          { category: 'role', id: 'knight', word: 'Knight', ja: '騎士' },
        ],
      }
      if (name === 'preview_name') return preview(payload)
      if (name === 'register_name') return ++attempts === 1 ? { reason: 'operation_conflict' } : { reason: 'ok', ...registered }
    })
    await mount(<App api={api} initialLanguage="ja" />, '/register')
    await click('button', '名前候補を作る')
    expect(host.textContent).toContain(htmlText)
    expect(host.querySelector('[data-synthetic]')).toBeNull()
    const checkbox = host.querySelector<HTMLInputElement>('input[type=checkbox]')!
    const submit = find<HTMLButtonElement>('button', 'この名前で登録')
    expect(submit.disabled).toBe(true)
    await act(async () => checkbox.click())
    expect(submit.disabled).toBe(false)
    const select = host.querySelectorAll('select')[2]
    await act(async () => {
      select.value = 'knight'
      select.dispatchEvent(new Event('change', { bubbles:true }))
    })
    expect(preview).toHaveBeenLastCalledWith(expect.objectContaining({ roleId: 'knight' }))
    expect(checkbox.checked).toBe(false)
    await act(async () => checkbox.click())
    await click('button', 'この名前で登録')
    expect(checkbox.checked).toBe(false)
    expect(preview).toHaveBeenCalledTimes(3)
    await act(async () => checkbox.click())
    await click('button', 'この名前で登録')
    expect(rpc.mock.calls.filter(([name]) => name === 'register_name')).toHaveLength(2)
    expect(host.textContent).toContain('復元キーを保管する')
    await click('button', '後で')
    expect(host.querySelector('h1')?.textContent).toBe('ヒット＆ブロー')
  })

  it('VT-15 VT-27 キー発行原文は表示中だけ、復元は二つの確認と受付再照会を行う', async () => {
    const fixture = { ...noAccount }
    const { api, rpc } = stub(fixture, (name, payload) => {
      if (name === 'issue_recovery') {
        fixture.hasRecoveryKey = true
        return { reason: 'ok', key: htmlText }
      }
      if (name === 'preview_recovery') return {
        reason: 'ok', challengeId: 'challenge', current: { matches: 1 }, target: { matches: 5, rating: 1600 },
        hasRecoveryKey: false, ignoredName: 'Never show this target',
      }
      if (name === 'confirm_recovery') {
        expect(payload).toMatchObject({ switchConfirmed: true, lossConfirmed: true, bindingGeneration: 1 })
        fixture.bindingGeneration = 2
        throw new Error('Synthetic connection interruption')
      }
      if (name === 'recovery_status') return { reason: 'ok', restored: true, bindingGeneration: 2 }
    })
    await mount(<App api={api} initialLanguage="en" />, '/me')
    await click('button', 'Issue or replace recovery key')
    const issued = host.querySelector<HTMLInputElement>('input[readonly]')
    expect(issued?.value).toBe(htmlText)
    expect(host.querySelector('[data-synthetic]')).toBeNull()
    expect(JSON.stringify(localStorage)).not.toContain(htmlText)
    expect(JSON.stringify(sessionStorage)).not.toContain(htmlText)
    await click('button', 'Close')
    expect(host.querySelector('input[readonly]')).toBeNull()
    await click('a', 'Recover with a key')
    const input = host.querySelector<HTMLInputElement>('input[type=password]')!
    input.value = htmlText
    await click('button', 'Preview recovery')
    expect(host.textContent).not.toContain('Never show this target')
    const boxes = host.querySelectorAll<HTMLInputElement>('input[type=checkbox]')
    const confirm = find<HTMLButtonElement>('button', 'Confirm recovery')
    await act(async () => boxes[0].click())
    expect(confirm.disabled).toBe(true)
    await act(async () => boxes[1].click())
    expect(confirm.disabled).toBe(false)
    await act(async () => confirm.click())
    expect(rpc).toHaveBeenCalledWith('recovery_status', expect.objectContaining({ operationId: expect.any(String) }))
    expect(host.textContent).toContain('Account recovered.')
    expect(host.querySelector('input[type=password]')).toBeNull()
  })

  it('VT-21 VT-27 公開ランキングは競技順位、版更新、暫定と安全な名前描画を扱う', async () => {
    let version = 'v1'
    const { api, subscribe, signIn } = stub(null, (name, payload) => {
      if (name !== 'public_rankings') return { reason: 'ok' }
      if (payload?.cursor) { version = 'v2'; return { reason: 'stale_state' } }
      const category = payload?.category
      const players = version === 'v2' ? [{ publicUserId: 'Newest', nameJa: 'Newest', rank: 1, score: 1500 }] : [
        { publicUserId: htmlText, nameJa: htmlText, rank: 1, score: 1500 },
        { publicUserId: 'Tied', nameJa: '同順位', rank: 1, score: 1500 },
        { publicUserId: 'Third', nameJa: '3位の名前', rank: 3, score: 1470 },
        { publicUserId: 'Fourth', nameJa: '4位の名前', rank: 4, score: 1415 },
      ]
      return {
        reason: 'ok', category, version, rows: players,
        ...(version === 'v1' ? { nextCursor: { category, version, score: 1415, publicUserId: 'Fourth' } } : {}),
      }
    })
    await mount(<App api={api} initialLanguage="en" />, '/rankings')
    expect(host.querySelector('[data-rank="2"]')?.textContent).toContain('Vacant')
    expect(host.querySelector('details summary')?.textContent).toBe('2 tied')
    expect(host.querySelector('[data-synthetic]')).toBeNull()
    expect(host.querySelector('details')?.textContent).toContain(htmlText)
    expect(host.querySelector('.rank-list')?.textContent).toContain('Fourth')
    expect(host.querySelector('.rank-list')?.textContent).not.toContain('Third')
    await click('button', 'Load more')
    expect(host.textContent).toContain('Newest')
    expect(host.textContent).not.toContain('Fourth')
    await click('button', 'Provisional Elo')
    expect(host.querySelector('.podium')).toBeNull()
    expect(host.textContent).toContain('1–4 valid random matches')
    expect(subscribe).not.toHaveBeenCalled()
    expect(signIn).not.toHaveBeenCalled()
  })

  it('VT-22 本人だけの方式別戦績、未記録、引分込み勝率', async () => {
    const { api, rpc } = stub(registered, (name, payload) => name === 'my_stats' ? {
      reason: 'ok', matches: payload?.mode === 'room' ? 3 : 0, wins: 2, draws: 1, losses: 0, winPercentage: payload?.mode === 'room' ? 66.7 : null,
      longestStreak: 2, currentStreak: 0, monthlyWins: 2, month: '2026-12-01', bestAttempts: null, rating: 1500, highestRating: 1500,
    } : { reason: 'ok' })
    await mount(<App api={api} initialLanguage="en" />, '/me')
    expect(host.textContent).toContain('Highest rating1500')
    expect(host.textContent).toContain('Win rate―')
    await click('button', 'Room matches')
    expect(rpc).toHaveBeenCalledWith('my_stats', { bindingGeneration: 1, mode: 'room' }, expect.anything())
    expect(host.textContent).toContain('Win rate66.7%')
    expect(host.textContent).not.toContain('Highest rating')
    expect(host.textContent).toContain('Fewest guesses―')
  })

  it('VT-01 VT-03 VT-04 テンキーとPC入力、メモ中・通常入力欄からの送信抑止', async () => {
    const { api } = stub(null)
    const submit = vi.fn()
    function InputExample() {
      const [draft, update] = useState(emptyDraft)
      return <>
        <input aria-label="Regular field" />
        <Pad draft={draft} update={update} submit={() => submit(draft.input)} enabled blocked={false} setup={false} waiting={false} />
      </>
    }
    await mount(<SessionProvider initialLanguage="en" api={api}><InputExample /></SessionProvider>)
    const keys = Array.from(host.querySelectorAll('.keypad button')).map(button => button.textContent)
    expect(keys).toEqual(['1','2','3','4','5','6','7','8','9','Clear','0','Delete'])
    const press = (key: string, node: EventTarget = window) => act(async () => { node.dispatchEvent(new KeyboardEvent('keydown', { key, bubbles: true, cancelable: true })) })
    for (const value of '01123') await press(value)
    await click('button', 'Deduction notes')
    await press('0')
    expect(host.querySelector('.possible')?.textContent).toBe('○')
    await press('Backspace')
    await press('Enter')
    expect(submit).not.toHaveBeenCalled()
    await click('button', 'Return to digit input')
    expect(find<HTMLButtonElement>('button', 'Enter digits').getAttribute('aria-pressed')).toBe('true')
    expect(host.querySelector('.possible')?.textContent).toBe('○')
    await press('9', host.querySelector('input')!)
    await press('Enter', host.querySelector('input')!)
    expect(submit).not.toHaveBeenCalled()
    await press('Enter')
    expect(submit).toHaveBeenCalledExactlyOnceWith('012')
  })

  it('VT-02 VT-07 VT-09 設定候補生成はローカルで、明示確定だけを送信する', async () => {
    const { api, rpc } = stub(null)
    const submit = vi.fn()
    function Setup() {
      const [draft, update] = useState(emptyDraft)
      const [enabled, setEnabled] = useState(false)
      return <>
        <button onClick={() => setEnabled(true)}>Reconnected</button>
        <Pad draft={draft} update={update} submit={() => submit(draft.input)} enabled={enabled} blocked={false} setup waiting={false} />
      </>
    }
    await mount(<SessionProvider initialLanguage="en" api={api}><Setup /></SessionProvider>)
    vi.spyOn(Math, 'random').mockReturnValue(0)
    try {
      await click('button', 'Choose random digits')
      expect(host.querySelector('.digit-display')?.textContent).toBe('012')
      expect(rpc).not.toHaveBeenCalled()
      expect(submit).not.toHaveBeenCalled()
      expect(find<HTMLButtonElement>('button', 'Set these digits').disabled).toBe(true)
      await click('button', 'Reconnected')
      await click('button', 'Set these digits')
      expect(submit).toHaveBeenCalledExactlyOnceWith('012')
    } finally { vi.restoreAllMocks() }
  })

  it('VT-11 15秒の一覧更新で同一IDの選択を保ち、満員と消滅を案内する', async () => {
    vi.useFakeTimers()
    let fetches = 0
    const a = { matchId: 'first', spectators: 0, spectatorLimit: 5, players: [{ slot: 1, nameEn: 'FirstRoom', nameJa: '先の部屋' }] }
    const b = { matchId: 'second', spectators: 0, spectatorLimit: 5, players: [{ slot: 1, nameEn: 'SecondRoom', nameJa: '後の部屋' }] }
    const { api, rpc, signIn } = stub(null, name => {
      if (name !== 'public_live_matches') return { reason: 'ok' }
      fetches++
      return { reason: 'ok', matches: fetches === 1 ? [a, b] : fetches === 2 ? [b, a] : [{ ...a, spectators: 5 }] }
    })
    await mount(<App api={api} initialLanguage="en" />, '/watch')
    const rows = () => host.querySelectorAll<HTMLButtonElement>('button.match-list-row')
    expect(rows()[0].querySelector('.live-action')?.textContent).toBe('Spectate')
    expect(host.querySelector('section.stack > button.primary')).toBeNull()
    await act(async () => rows()[0].click())
    expect(rows()[0].getAttribute('aria-pressed')).toBe('true')
    expect(find<HTMLButtonElement>('section.stack > button.primary', 'Spectate').disabled).toBe(false)
    await act(async () => { await vi.advanceTimersByTimeAsync(14999) })
    expect(rpc).toHaveBeenCalledTimes(1)
    await act(async () => { await vi.advanceTimersByTimeAsync(1) })
    expect(rows()[1].textContent).toContain('FirstRoom')
    expect(rows()[1].getAttribute('aria-pressed')).toBe('true')
    await act(async () => { await vi.advanceTimersByTimeAsync(15000) })
    expect(host.textContent).toContain('The selected match is full or has ended.')
    expect(find<HTMLButtonElement>('section.stack > button.primary', 'Spectate').disabled).toBe(true)
    expect(signIn).not.toHaveBeenCalled()
  })

  it('VT-19 RPCの内部詳細を表示せず、手動再取得で回復できる', async () => {
    let available = false
    const { api } = stub(null, () => available
      ? { reason: 'ok', category: 'official_elo', version: 'v1', rows: [] }
      : { reason: 'unavailable', message: 'example internal SQL and private details' })
    await mount(<App api={api} initialLanguage="en" />, '/rankings')
    expect(host.querySelector('[role=alert]')?.textContent).toContain('temporarily unavailable')
    expect(host.textContent).not.toContain('example internal SQL')
    available = true
    await click('button', 'Refresh rankings')
    expect(host.querySelector('[role=alert]')).toBeNull()
    expect(host.textContent).toContain('No eligible players yet.')
  })


  it('VT-06 VT-18 VT-20 遊び方・言語切替で対戦時計と下書きを維持する', async () => {
    vi.useFakeTimers({ toFake: ['performance', 'setInterval', 'clearInterval', 'Date'] })
    const id = '11111111-1111-1111-1111-111111111111'
    const active = { ...registered, serverTime: '2026-12-07T00:00:00Z', participation: {
      id, matchId: id, state: 'playing', role: 'player', mode: 'room', turnNo: 1, turnSlot: 1, version: 1, historyTail: 0,
      mySecret: '345', deadlineAt: '2026-12-07T00:01:30Z',
      players: [{ slot: 1, nameEn: registered.publicUserId, nameJa: registered.nameJa }, { slot: 2, nameEn: 'OtherFox', nameJa: '相手' }],
    } }
    const { api, rpc } = stub(active, name => name === 'get_participation' ? { reason: 'ok', ...active } : { reason: 'ok' })
    await mount(<App api={api} initialLanguage="en" />, '/play/' + id)
    const press = (key: string) => act(async () => { window.dispatchEvent(new KeyboardEvent('keydown', { key, cancelable: true })) })
    for (const value of '012') await press(value)
    await click('button', 'Deduction notes')
    await press('9')
    const clock = host.querySelector('[role=timer]')
    expect(clock?.textContent).toBe('01:30')
    await click('button', 'How to play')
    expect(host.querySelector('dialog[open]')?.textContent).toContain('Take turns guessing')
    const count = rpc.mock.calls.length
    await act(async () => { await vi.advanceTimersByTimeAsync(1200) })
    expect(clock?.textContent).toBe('01:29')
    expect(rpc.mock.calls).toHaveLength(count)
    await click('button', 'Close')
    await click('button', 'JP')
    expect(host.querySelector('h1')?.textContent).toBe('対戦')
    expect(host.querySelector('.possible')?.textContent).toBe('○')
    expect(Array.from(host.querySelectorAll('.digit-display')).at(-1)?.textContent).toBe('012')
    expect(rpc.mock.calls.some(([name]) => name === 'submit_guess')).toBe(false)
  })

})

const reviewMatch = '22222222-2222-2222-2222-222222222222'
const reviewTime = '2026-12-07T00:00:00Z'
const reviewDeadline = '2026-12-07T00:01:00Z'

function gameFixture(phase: 'setup' | 'playing', extra: object = {}) {
  return {
    ...registered, reason: 'ok', serverTime: reviewTime, participationGeneration: 2,
    participation: { id: reviewMatch, matchId: reviewMatch, state: phase, mode: 'room', role: 'player',
      deadlineAt: reviewDeadline, version: 1, turnNo: phase === 'setup' ? 0 : 1, turnSlot: 1, historyTail: 0, ...extra },
  }
}

function press(key: string, target: EventTarget = window) {
  const event = new KeyboardEvent('keydown', { key, bubbles: true, cancelable: true })
  target.dispatchEvent(event)
  return event
}

describe('PR #11の指摘対応', () => {
  it('VT-07 VT-20 設定キャンセル確認中に対戦が始まっても棄権しない', async () => {
    let current = gameFixture('setup', { mySecret: '345' })
    const { api, rpc } = stub(registered, name => name === 'get_participation' ? current : { reason: 'ok' })
    await mount(<App api={api} initialLanguage="en" />, '/play/' + reviewMatch)
    await click('button', 'Cancel setup')
    current = gameFixture('playing', { version: 2, mode: 'random' })
    await act(async () => window.dispatchEvent(new Event('focus')))
    expect(host.querySelector('dialog')?.textContent).toContain('Cancel setup')
    expect(host.querySelector('dialog')?.textContent).not.toContain('counts as a loss')
    const confirm = find<HTMLButtonElement>('button', 'Confirm and continue')
    expect(confirm.disabled).toBe(true)
    await act(async () => {
      expect(press('Enter', confirm).defaultPrevented).toBe(true)
      confirm.click()
      confirm.click()
    })
    expect(rpc.mock.calls.filter(([name]) => ['cancel_setup', 'forfeit'].includes(name))).toEqual([])
    expect(host.querySelector('h1')?.textContent).toBe('Match')
  })

  it('VT-07 確認中に期限へ到達すると Enter・クリック・連打で操作を送らない', async () => {
    vi.useFakeTimers()
    const current = { ...gameFixture('playing'), serverTime: '2026-12-07T00:00:59Z' }
    const { api, rpc } = stub(registered, name => name === 'get_participation' ? current : { reason: 'ok' })
    await mount(<App api={api} initialLanguage="en" />, '/play/' + reviewMatch)
    for (const digit of '012') await act(async () => { press(digit) })
    await click('button', 'Forfeit')
    const confirm = find<HTMLButtonElement>('button', 'Confirm and continue')
    await act(async () => { expect(press('Enter', confirm).defaultPrevented).toBe(true) })
    current.serverTime = reviewDeadline
    await act(async () => vi.advanceTimersByTimeAsync(1000))
    expect(confirm.disabled).toBe(true)
    await act(async () => { confirm.click(); confirm.click() })
    expect(rpc.mock.calls.filter(([name]) => name === 'forfeit' || name === 'submit_guess')).toEqual([])
  })

  it.each([
    ['setup', 'set_secret'], ['setup', 'cancel_setup'], ['playing', 'submit_guess'], ['playing', 'forfeit'],
  ] as const)('DB-42 %s の自動保留で期限前の %s を許可する', async (phase, command) => {
    const current = gameFixture(phase, { status: 'checking', changesBlocked: false })
    const { api, rpc } = stub(registered, name => name === 'get_participation' ? current : { reason: 'ok' })
    await mount(<App api={api} initialLanguage="en" />, '/play/' + reviewMatch)
    if (command === 'set_secret' || command === 'submit_guess') {
      for (const digit of '012') await act(async () => { press(digit) })
      await click('button', command === 'set_secret' ? 'Set these digits' : 'Submit guess')
    } else {
      await click('button', command === 'cancel_setup' ? 'Cancel setup' : 'Forfeit')
      const confirm = find<HTMLButtonElement>('button', 'Confirm and continue')
      await act(async () => { confirm.click(); confirm.click() })
    }
    expect(rpc.mock.calls.filter(([name]) => name === command)).toHaveLength(1)
  })

  it.each(['blocked', 'expired', 'offline'] as const)('DB-42 %s の状態では操作を無効化する', async state => {
    const current = {
      ...gameFixture('playing', { status: 'checking', changesBlocked: state === 'blocked' }),
      serverTime: state === 'expired' ? reviewDeadline : reviewTime,
    }
    const { api, rpc } = stub(registered, name => name === 'get_participation' ? current : { reason: 'ok' })
    await mount(<App api={api} initialLanguage="en" />, '/play/' + reviewMatch)
    if (state === 'offline') await act(async () => window.dispatchEvent(new Event('offline')))
    expect(find<HTMLButtonElement>('button', 'Forfeit').disabled).toBe(true)
    for (const key of '012') await act(async () => { press(key) })
    await act(async () => { press('Enter') })
    expect(rpc.mock.calls.filter(([name]) => name === 'forfeit' || name === 'submit_guess')).toEqual([])
  })

  it('VT-15 初回匿名発行の原文を表示してコピーでき、失効後は表示しない', async () => {
    let hasKey = false
    const { api, session, signIn, onSession, rpc } = stub(null, name => {
      if (name === 'bootstrap') return { ...noAccount, hasRecoveryKey: hasKey }
      if (name === 'issue_recovery') { hasKey = true; return { reason: 'ok', key: htmlText } }
      return { reason: 'ok' }
    })
    signIn.mockImplementation(async () => {
      session.mockResolvedValue('new-session')
      onSession.mock.calls[0][0]('new-session')
      return 'new-session'
    })
    const copy = vi.spyOn(navigator.clipboard, 'writeText').mockResolvedValue(undefined)
    try {
      await mount(<App api={api} initialLanguage="en" />, '/me')
      await click('button', 'Issue or replace recovery key')
      expect(signIn).toHaveBeenCalledTimes(1)
      expect(host.querySelector<HTMLInputElement>('input[readonly]')?.value).toBe(htmlText)
      expect(host.textContent).toContain('store it somewhere safe')
      await click('button', 'Copy')
      expect(copy).toHaveBeenCalledExactlyOnceWith(htmlText)
      expect(JSON.stringify([localStorage, sessionStorage, location.href, rpc.mock.calls])).not.toContain(htmlText)
      session.mockResolvedValue(null)
      await act(async () => onSession.mock.calls[0][0](null))
      expect(host.querySelector('input[readonly]')).toBeNull()
    } finally { copy.mockRestore() }
  })

  it('VT-15 発行応答消失後は本人を照会し、登録済み本人の再発行を確認する', async () => {
    const fixture = { ...registered }
    const { api, rpc, onSession, session } = stub(fixture, (name, payload) => {
      if (name === 'my_stats') return { reason: 'unavailable' }
      if (name !== 'issue_recovery') return { reason: 'ok' }
      if (payload?.replaceConfirmed === true) return { reason: 'ok', key: htmlText }
      fixture.hasRecoveryKey = true
      throw new Error('Synthetic lost response')
    })
    await mount(<App api={api} initialLanguage="en" />, '/me')
    await click('button', 'Issue or replace recovery key')
    expect(rpc.mock.calls.at(-1)?.[0]).toBe('bootstrap')
    expect(host.querySelector('input[readonly]')).toBeNull()
    expect(host.textContent).toContain('replace your recovery key')
    await click('button', 'Issue or replace recovery key')
    expect(host.textContent).toContain('revokes the previous key')
    await click('button', 'Confirm and continue')
    expect(host.querySelector<HTMLInputElement>('input[readonly]')?.value).toBe(htmlText)
    session.mockResolvedValue('another-session')
    await act(async () => onSession.mock.calls[0][0]('another-session'))
    expect(host.querySelector('input[readonly]')).toBeNull()
    await click('button', 'Issue or replace recovery key')
    await click('button', 'Confirm and continue')
    await click('a', 'Recover with a key')
    expect(host.querySelector('input[readonly]')).toBeNull()
  })

  it.each([
    [17, '+17', 'increase'],
    [-17, '−17', 'decrease'],
    [0, '±0', 'unchanged'],
  ] as const)('VT-12 レート変動 %s の表示順・符号・色の指定は日英で共通', async (delta, label, direction) => {
    const { api } = stub(registered, name => {
      if (name === 'get_participation') return { reason: 'ok', serverTime: reviewTime, participationGeneration: 2, participation: { state: 'none' } }
      if (name === 'get_result') return {
        reason: 'ok', matchId: reviewMatch, state: 'finished', mode: 'random',
        settlement: { ratingBefore: 1500, ratingDelta: delta, ratingAfter: 1500 + delta, matches: 1 },
      }
      return { reason: 'ok' }
    })
    await mount(<App api={api} initialLanguage="en" />, '/results/' + reviewMatch)
    const verifyRating = () => {
      const rating = host.querySelector('.rating-change')!
      expect(Array.from(rating.children, element => element.lastChild?.textContent)).toEqual(['1500', label, '→', String(1500 + delta)])
      expect(rating.querySelector('b')?.dataset.direction).toBe(direction)
    }
    verifyRating()
    await click('button', 'JP')
    verifyRating()
  })

  it.each(['player', 'spectator'] as const)('VT-13 %s の通信未確認中にトップへ直接離脱せず、同じ操作を再試行する', async role => {
    const command = role === 'player' ? 'close_rematch' : 'set_watch_continuation'
    const open = role === 'player' ? { status: 'open', mySlot: 1 } : { status: 'open', watchId: 'viewer', watchWants: true }
    let attempts = 0
    let readable = true
    const { api, rpc } = stub(registered, name => {
      if (name === 'get_participation') {
        if (!readable) throw new Error('Synthetic outage')
        return { reason: 'ok', serverTime: reviewTime, participationGeneration: 2, participation: { state: 'none' } }
      }
      if (name === 'get_result') return { reason: 'ok', matchId: reviewMatch, state: 'not_started', rematch: open }
      if (name === command) {
        if (++attempts === 1) { readable = false; throw new Error('Synthetic lost response') }
        return { reason: 'ok', rematch: role === 'player' ? { status: 'closed' } : { status: 'open' } }
      }
      return { reason: 'ok' }
    })
    await mount(<App api={api} initialLanguage="en" />, '/results/' + reviewMatch)
    await click('button', 'Return home')
    expect(host.querySelector('h1')?.textContent).toBe('Match result')
    expect(find<HTMLButtonElement>('button', 'Return home').disabled).toBe(true)
    expect(Array.from(host.querySelectorAll('a')).some(a => a.textContent === 'Return home')).toBe(false)
    readable = true
    await click('button', 'Refresh')
    await click('button', 'Return home')
    expect(host.querySelector('h1')?.textContent).toBe('Bulls and Cows')
    const calls = rpc.mock.calls.filter(([name]) => name === command)
    expect(calls).toHaveLength(2)
    expect(calls[0][1]).toEqual(calls[1][1])
  })

  it('VT-13 観戦継続の枠が不足した場合、手動でルーム観戦を再試行する', async () => {
    const { api, rpc } = stub(noAccount, name => {
      if (name === 'get_participation') return { reason: 'ok', serverTime: reviewTime, participationGeneration: 2, participation: { state: 'none' } }
      if (name === 'get_result') return {
        reason: 'ok', matchId: reviewMatch, state: 'not_started',
        rematch: { status: 'started', watchStatus: 'full', watchRetryCode: 'AB3X7K' },
      }
      return { reason: 'full' }
    })
    await mount(<App api={api} initialLanguage="en" />, '/results/' + reviewMatch)
    expect(rpc.mock.calls.filter(([name]) => name === 'join_spectator')).toEqual([])
    await click('button', 'Spectate')
    expect(rpc).toHaveBeenCalledWith('join_spectator', expect.objectContaining({ code: 'AB3X7K' }))
    expect(host.querySelector('h1')?.textContent).toBe('Match result')
  })

  it.each([true, false])('VT-07 VT-08 VT-14 数字確定済みの設定キャンセルを再読み込みで照合する（受理済み %s）', async accepted => {
    let current: object = gameFixture('setup', { mySecret: '345' })
    let attempts = 0
    const { api, rpc } = stub(registered, name => {
      if (name === 'get_participation') return current
      if (name === 'get_result') return { reason: 'ok', matchId: reviewMatch, state: 'not_started' }
      if (name === 'cancel_setup') {
        if (++attempts === 1) {
          current = { reason: 'unavailable' }
          throw new Error('Synthetic lost response')
        }
        current = ended
      }
      return { reason: 'ok' }
    })
    const ended = { reason: 'ok', serverTime: reviewTime, participationGeneration: 3, participation: { state: 'none' },
      lastResult: { matchId: reviewMatch, state: 'not_started' } }
    await mount(<App key="original" api={api} initialLanguage="en" />, '/play/' + reviewMatch)
    await click('button', 'Cancel setup')
    await click('button', 'Confirm and continue')
    expect(JSON.stringify(sessionStorage)).toContain('cancel_setup')
    expect(JSON.stringify(sessionStorage)).not.toContain('345')
    current = accepted ? ended : gameFixture('setup', { mySecret: '345' })
    await mount(<App key="reloaded" api={api} initialLanguage="en" />, '/play/' + reviewMatch)
    expect(host.querySelector('h1')?.textContent).toBe('Match result')
    const calls = rpc.mock.calls.filter(([name]) => name === 'cancel_setup')
    expect(calls).toHaveLength(accepted ? 1 : 2)
    if (!accepted) expect(calls[0][1]).toEqual(calls[1][1])
    expect(JSON.stringify(sessionStorage)).not.toContain('cancel_setup')
  })

  it('VT-15 匿名認証の完了前に画面を離れた場合はキーを発行しない', async () => {
    let finishSignIn: (id: string) => void = () => undefined
    const { api, signIn, rpc } = stub(null, name => name === 'bootstrap' ? noAccount : { reason: 'ok' })
    signIn.mockImplementation(() => new Promise(resolve => { finishSignIn = resolve }))
    await mount(<App api={api} initialLanguage="en" />, '/me')
    await click('button', 'Issue or replace recovery key')
    expect(signIn).toHaveBeenCalledTimes(1)
    await act(async () => host.querySelector<HTMLAnchorElement>('a[aria-label="Return home"]')!.click())
    expect(host.querySelector('h1')?.textContent).toBe('Bulls and Cows')
    await act(async () => finishSignIn('new-session'))
    expect(rpc.mock.calls.filter(([name]) => name === 'issue_recovery')).toEqual([])
  })

  it('VT-15 同じ認証IDでもbindingが切り替われば原文を破棄する', async () => {
    const fixture = { ...noAccount }
    const { api } = stub(fixture, name => {
      if (name === 'issue_recovery') { fixture.hasRecoveryKey = true; return { reason: 'ok', key: htmlText } }
      return { reason: 'ok' }
    })
    function SwitchBinding() {
      const { refreshAccount } = useSession()
      return <button onClick={() => { fixture.bindingGeneration++; void refreshAccount() }}>Switch binding</button>
    }
    await mount(<SessionProvider api={api} initialLanguage="en"><SwitchBinding /><AccountPage /></SessionProvider>, '/me')
    await click('button', 'Issue or replace recovery key')
    expect(host.querySelector<HTMLInputElement>('input[readonly]')?.value).toBe(htmlText)
    await click('button', 'Switch binding')
    expect(host.querySelector('input[readonly]')).toBeNull()
  })

  it('VT-15 発行応答消失後に本人照会も失敗した場合は照会を再試行できる', async () => {
    let issued = false
    let readable = true
    const { api, rpc, session } = stub(null, name => {
      if (name === 'bootstrap') return readable ? { ...noAccount, hasRecoveryKey: issued } : { reason: 'unavailable' }
      if (name === 'issue_recovery') {
        issued = true
        readable = false
        throw new Error('Synthetic lost response')
      }
      return { reason: 'ok' }
    })
    session.mockResolvedValue('existing-session')
    await mount(<App api={api} initialLanguage="en" />, '/me')
    await click('button', 'Issue or replace recovery key')
    await click('button', 'Check issuance status')
    expect(rpc.mock.calls.filter(([name]) => name === 'issue_recovery')).toHaveLength(1)
    readable = true
    await click('button', 'Check issuance status')
    expect(host.textContent).toContain('replace your recovery key')
    expect(host.querySelector('input[readonly]')).toBeNull()
  })

  it('VT-13 再読み込みで受付を閉じず、期限エラーだけでは離脱成功にしない', async () => {
    let status = 'open'
    const { api, rpc } = stub(registered, name => {
      if (name === 'get_participation') return { reason: 'ok', serverTime: reviewTime, participationGeneration: 2, participation: { state: 'none' } }
      if (name === 'get_result') return { reason: 'ok', matchId: reviewMatch, state: 'not_started', rematch: { status, mySlot: 1 } }
      if (name === 'close_rematch') {
        status = 'expired'
        return { reason: 'expired' }
      }
      return { reason: 'ok' }
    })
    await mount(<App key="original" api={api} initialLanguage="en" />, '/results/' + reviewMatch)
    await mount(<App key="reloaded" api={api} initialLanguage="en" />, '/results/' + reviewMatch)
    expect(rpc.mock.calls.filter(([name]) => name === 'close_rematch')).toEqual([])
    await click('button', 'Return home')
    expect(host.querySelector('h1')?.textContent).toBe('Match result')
    expect(host.textContent).toContain('The rematch offer has ended.')
    await click('a', 'Return home')
    expect(host.querySelector('h1')?.textContent).toBe('Bulls and Cows')
    expect(rpc.mock.calls.filter(([name]) => name === 'close_rematch')).toHaveLength(1)
  })

  it.each(['owner', 'binding', 'match', 'phase', 'generation', 'auth'] as const)(
    'VT-14 %s が変わった保留操作を破棄し再送しない', async changed => {
      const oldMatch = '33333333-3333-3333-3333-333333333333'
      const matchId = changed === 'match' ? oldMatch : reviewMatch
      const owner = changed === 'owner' ? 'old-session' : 'existing-session'
      const bindingGeneration = changed === 'binding' ? 9 : 1
      tabValue('play-draft', JSON.stringify({
        scope: owner + ':' + bindingGeneration + '/' + matchId + '/setup',
        draft: { input: '', mode: 'digits', marks: {} },
        pending: { name: 'cancel_setup', operationId: 'cancel-operation', matchId, bindingGeneration,
          participationGeneration: changed === 'generation' ? 1 : 2, phase: 'setup', confirmed: true },
      }))
      const current = gameFixture(changed === 'phase' ? 'playing' : 'setup', { mySecret: '345' })
      const { api, rpc } = stub(changed === 'auth' ? null : registered, name => name === 'get_participation' ? current : { reason: 'ok' })
      await mount(<App api={api} initialLanguage="en" />, '/play/' + reviewMatch)
      expect(rpc.mock.calls.filter(([name]) => name === 'cancel_setup')).toEqual([])
      expect(tabValue('play-draft') ?? '').not.toContain('cancel-operation')
    })

  it('VT-14 ストレージへの保存を拒否されても同じ操作をメモリーから再送する', async () => {
    let attempts = 0
    const current = gameFixture('setup', { mySecret: '345' })
    const { api, rpc } = stub(registered, name => {
      if (name === 'get_participation') return current
      if (name === 'cancel_setup' && ++attempts === 1) throw new Error('Synthetic lost response')
      return { reason: 'ok' }
    })
    const setItem = vi.fn(() => { throw new Error('Storage denied') })
    vi.stubGlobal('sessionStorage', { setItem, getItem: () => null, removeItem: () => undefined })
    await mount(<App api={api} initialLanguage="en" />, '/play/' + reviewMatch)
    await click('button', 'Cancel setup')
    await click('button', 'Confirm and continue')
    const calls = rpc.mock.calls.filter(([name]) => name === 'cancel_setup')
    expect(calls).toHaveLength(2)
    expect(calls[0][1]).toEqual(calls[1][1])
    expect(setItem).toHaveBeenCalled()
    expect(tabValue('play-draft')).toBeNull()
  })
  it('VT-14 設定確定の応答不明時は秘密数字を保存せず、再読込後も送信しない', async () => {
    let readable = true
    const current = gameFixture('setup')
    const { api, rpc } = stub(registered, name => {
      if (name === 'get_participation') return readable ? current : { reason: 'unavailable' }
      if (name === 'set_secret') {
        readable = false
        throw new Error('Synthetic lost response')
      }
      return { reason: 'ok' }
    })
    await mount(<App key="original" api={api} initialLanguage="en" />, '/play/' + reviewMatch)
    for (const digit of '789') await act(async () => { press(digit) })
    await click('button', 'Set these digits')
    expect(tabValue('play-draft')).toContain('set_secret')
    expect(tabValue('play-draft')).not.toContain('"digits":"789"')
    expect(tabValue('play-draft')).not.toContain('"input":"789"')
    readable = true
    await mount(<App key="reloaded" api={api} initialLanguage="en" />, '/play/' + reviewMatch)
    expect(rpc.mock.calls.filter(([name]) => name === 'set_secret')).toHaveLength(1)
    expect(find<HTMLButtonElement>('button', 'Set these digits').disabled).toBe(true)
    expect(tabValue('play-draft')).not.toContain('set_secret')
  })
})
