import { useEffect, useId, useLayoutEffect, useRef, useState } from 'react'
import {
  alignedHistory, clockReading, editDraft, gameKey, historyFollows, keypad, randomDigits, validDigits,
  type Draft, type Guess, type Player, type Slot,
} from '../lib/game'
import { preference } from '../lib/identity'
import { useSession } from './session'

export function useClock(serverTime: string | undefined, deadlineAt: string | undefined, receivedAt: number, expire: () => void) {
  const [now, setNow] = useState(() => performance.now())
  const reading = serverTime && deadlineAt ? clockReading({ serverTime, deadlineAt, receivedAt }, now) : undefined
  const notified = useRef<string | undefined>(undefined)
  useEffect(() => {
    if (!deadlineAt) return
    const interval = setInterval(() => setNow(performance.now()), 200)
    return () => clearInterval(interval)
  }, [deadlineAt])
  const timesUp = reading?.seconds === 0
  useEffect(() => {
    if (timesUp && deadlineAt !== notified.current) {
      notified.current = deadlineAt
      expire()
    }
  }, [deadlineAt, expire, timesUp])
  return reading
}

export function Timer({ reading, duration, label }: { reading: ReturnType<typeof useClock>; duration: number; label?: string }) {
  const { t } = useSession()
  const id = useId()
  if (!reading) return null
  return <div className={`clock ${reading.tone}`}>
    {label && <strong>{label}</strong>}
    <span id={id} role="timer" aria-label={t('残り時間', 'Time remaining')}>{reading.text}</span>
    <progress aria-labelledby={id} value={reading.seconds} max={duration} />
    {reading.seconds === 0 && <small role="status">{t('結果確認中', 'Checking result')}</small>}
  </div>
}

export function Digits({ value, label, entry = false, highlights }: {
  value: string; label: string; entry?: boolean; highlights?: ('hit' | 'blow')[]
}) {
  return <div className="digit-display" role="group" aria-label={label}>
    {[0, 1, 2].map(index => <span key={index} className={entry && index === value.length ? 'next-digit' : highlights?.[index]}>{value[index] || '–'}</span>)}
  </div>
}

export function Pad({ draft, update, submit, enabled, blocked, setup, waiting }: {
  draft: Draft; update: (next: Draft) => void; submit: () => void; enabled: boolean; blocked: boolean;
  setup: boolean; waiting: boolean;
}) {
  const { t } = useSession()
  const memo = draft.mode === 'memo'
  const entryHint = waiting
    ? t('相手の手番中も次の推理を準備できます。', 'You can prepare a guess during your opponent’s turn.')
    : t('異なる3つの数字を選んでください。', 'Choose three different digits.')
  const memoHint = t('未分類 → ○ 候補 → × 除外', 'Unmarked → ○ Possible → × Excluded')
  const canSubmit = enabled && !blocked && !memo && validDigits(draft.input)
  useEffect(() => {
    const onKey = (event: KeyboardEvent) => {
      if (event.defaultPrevented || event.isComposing || event.ctrlKey || event.altKey || event.metaKey || blocked) return
      const target = event.target
      const editing = target instanceof HTMLElement && !!target.closest('input,select,textarea,[contenteditable],dialog')
      const nativeEnter = event.key === 'Enter' && target instanceof HTMLElement && !!target.closest('button,a,summary')
      const key = gameKey(event.key, !!document.querySelector('dialog[open]'), editing || nativeEnter)
      if (!key) return
      event.preventDefault()
      if (key === 'submit') {
        if (canSubmit && !event.repeat) submit()
      } else update(editDraft(draft, key))
    }
    window.addEventListener('keydown', onKey)
    return () => window.removeEventListener('keydown', onKey)
  }, [blocked, canSubmit, draft, submit, update])

  return <section className="stack control-card" aria-label={setup ? t('秘密の数字の入力', 'Secret number entry') : t('推理の入力', 'Guess entry')}>
    {setup && <div className="entry-intro">
      <h2>{t('秘密の数字を決めよう', 'Choose your secret number')}</h2>
      <p className="muted">{entryHint}</p>
    </div>}
    <Digits value={draft.input} label={t('入力中の数字', 'Current digits')} entry />
    {!setup && <div className="segments grid" role="group" aria-label={t('操作モード', 'Input mode')}>
      <button aria-pressed={!memo} disabled={blocked} onClick={() => update({ ...draft, mode: 'digits' })}>{t('数字入力', 'Enter digits')}</button>
      <button aria-pressed={memo} disabled={blocked} onClick={() => update({ ...draft, mode: 'memo' })}>{t('推理メモ', 'Deduction notes')}</button>
    </div>}
    {!setup && <p className="muted pad-hint">
      <span aria-hidden={memo}>{entryHint}</span>
      <span aria-hidden={!memo}>{memoHint}</span>
    </p>}
    <div className="keypad">
      {keypad.map(key => {
        const number = key.length === 1
        const mark = draft.marks[key]
        const hint = mark === 1 ? t('候補', 'Possible') : mark === 2 ? t('除外', 'Excluded') : t('未分類', 'Unmarked')
        const title = number ? key : key === 'clear' ? (memo ? t('メモ消去', 'Clear notes') : t('クリア', 'Clear')) : t('1桁削除', 'Delete')
        return <button key={key} type="button" className={number ? 'digit-key' : 'edit-key'} data-mark={mark} aria-label={number && !setup ? `${title} · ${hint}` : title}
          aria-disabled={blocked || (memo ? key === 'delete' : number ? draft.input.length === 3 || draft.input.includes(key) : draft.input.length === 0)}
          onClick={() => { if (!blocked) update(editDraft(draft, key)) }}>
          {title}{mark && <small aria-hidden="true" className={mark === 1 ? 'possible' : 'excluded'}>{mark === 1 ? '○' : '×'}</small>}
        </button>
      })}
    </div>
    {setup && <button className="prominent" disabled={blocked} onClick={() => update({ ...draft, input: randomDigits() })}>{t('ランダムで選ぶ', 'Choose random digits')}</button>}
    {!setup && memo
      ? <button className="primary" disabled={blocked} onClick={() => update({ ...draft, mode: 'digits' })}>{t('数字入力に戻る', 'Return to digit input')}</button>
      : <button className="primary" disabled={!canSubmit} onClick={submit}>{setup ? t('この数字で確定', 'Set these digits') : t('推理を確定', 'Submit guess')}</button>}
    {setup && <small className="muted pad-hint">{t('確定後は変更できません。', 'Your secret is fixed once confirmed.')}</small>}
  </section>
}

function GuessCells({ guess }: { guess?: Guess }) {
  return <>
    <td><strong className="guess-value">{guess?.digits ?? '–'}</strong></td>
    <td>{guess && <span className="hit">{guess.hits}</span>}</td>
    <td>{guess && <span className="blow">{guess.blows}</span>}</td>
  </>
}

export function Players({ players, spectator, local, active }: { players: Player[]; spectator: boolean; local?: Slot; active?: Slot }) {
  const { t, language } = useSession()
  const ordered = local === 2 && !spectator ? [...players].reverse() : players
  return <div className="grid player-grid">
    {ordered.map(player => <div key={player.slot ?? player.nameEn} className="player" data-emphasis={active !== undefined ? player.slot === active : player.slot === local}>
      <small>{!spectator && player.slot ? (player.slot === local ? t('あなた', 'You') : t('相手', 'Opponent')) + ' · ' : ''}{player.slot ? player.slot === 1 ? t('先攻', 'First') : t('後攻', 'Second') : t('ルーム作成者', 'Room host')}</small>
      <strong>{language === 'ja' ? player.nameJa : player.nameEn}</strong>
      {player.rating !== undefined && player.rating !== null && <small>{t('レート', 'Rating')} {player.rating}</small>}
      {player.attempts !== undefined && <small>{t('推理回数', 'Guesses')} {player.attempts}</small>}
    </div>)}
  </div>
}

export function History({ history, left, spectator, fixed = false }: { history: Guess[]; left: Slot; spectator: boolean; fixed?: boolean }) {
  const { t } = useSession()
  const storageKey = spectator ? 'spectator-history' : 'player-history'
  const [mode, setMode] = useState(() => fixed ? 'both' : preference(storageKey) ?? 'both')
  const box = useRef<HTMLDivElement>(null)
  const follow = useRef(true)
  const rows = alignedHistory(history, left)
  const length = history.length
  useLayoutEffect(() => {
    if (follow.current && box.current) box.current.scrollTop = box.current.scrollHeight
  }, [length, mode])
  const leftLabel = spectator ? t('先攻', 'First') : t('あなた', 'You')
  const rightLabel = spectator ? t('後攻', 'Second') : t('相手', 'Opponent')
  const label = t('推理履歴', 'Guess history')
  const columns = [mode !== 'right' ? leftLabel : undefined, mode !== 'left' ? rightLabel : undefined].filter(label => label !== undefined)
  return <section className="stack history" aria-label={label}>
    {!fixed && <div className="history-modes segments" role="group" aria-label={t('履歴の表示', 'History display')}>
      {[['left', spectator ? t('先攻のみ', 'First only') : t('自分のみ', 'Mine only')], ['both', t('左右比較', 'Compare')],
        ...(spectator ? [['right', t('後攻のみ', 'Second only')]] : [])].map(([value, text]) => <button key={value} aria-pressed={mode === value}
        onClick={() => { preference(storageKey, value); setMode(value) }}>{text}</button>)}
    </div>}
    <div ref={box} className="history-scroll" tabIndex={0} role="region" aria-label={label}
      onScroll={event => {
        const viewport = event.currentTarget
        follow.current = historyFollows(viewport.scrollTop, viewport.clientHeight, viewport.scrollHeight)
      }}>
      <table className="history-table" data-sides={columns.length}>
        <colgroup><col className="history-number" /></colgroup>
        {columns.map(label => <colgroup key={label}><col /><col className="history-hit" /><col /></colgroup>)}
        <thead><tr><th rowSpan={2} scope="col">#</th>
          {columns.map((label, index) => <th key={index} scope="colgroup" colSpan={3}>{label}</th>)}
        </tr><tr>
          {columns.map((_, index) => [t('数字', 'Digits'), 'HIT', 'BLOW'].map(text =>
            <th key={index + text} scope="col">{text}</th>))}
        </tr></thead>
        <tbody>{rows.map(([first, second], index) => <tr key={index}>
          <th scope="row">{index + 1}</th>
          {mode !== 'right' && <GuessCells guess={first} />}
          {mode !== 'left' && <GuessCells guess={second} />}
        </tr>)}</tbody>
      </table>
      {!length && <p className="muted">{t('確定した推理はここに表示されます。', 'Confirmed guesses will appear here.')}</p>}
    </div>
  </section>
}
