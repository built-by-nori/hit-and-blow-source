import { useCallback, useEffect, useRef, useState, type ReactNode } from 'react'
import { Link, useLocation, useNavigate, useParams } from 'react-router'
import { ApiError, checked, reasonOf, type Payload } from '../lib/api'
import { tabValue } from '../lib/identity'
import {
  playChangesBlocked, readDraft, resultActions, resultDetails, type Draft, type GameProfile, type MatchResult,
  type Participation, type PlayCommand, type Slot,
} from '../lib/game'
import { draftKey, GameConnection, initialView, playScope, putSpectatorConnection, savePlayDraft, type GameView } from '../lib/game-connection'
import { Busy, Confirm, Dialog, Icon, Notice, PageHeading, Progress, ScreenHeader } from './ui'
import { Digits, History, Pad, Players, Timer, useClock } from './GameUI'
import { useAction } from './IdentityScreens'
import { useAdmission } from './Admission'
import { RulesBody } from './Rules'
import { useStats } from './useStats'
import { useSession } from './session'

type Owner = NonNullable<ReturnType<typeof useSession>['account']>
export function ResumeMatch() {
  const { account, t, refreshAccount } = useSession()
  const scope = account?.scope
  useEffect(() => {
    if (scope) void refreshAccount().catch(() => undefined)
  }, [scope, refreshAccount])
  const profile = account?.profile as GameProfile | undefined
  const id = profile?.participation?.id
  const previous = profile?.lastResult?.matchId
  if (id) return <Link className="button prominent" to={'/play/' + id}>{t('参加中の画面に戻る', 'Resume current participation')}</Link>
  if (previous) return <Link className="button" to={'/results/' + previous}>{t('直近の試合結果', 'Latest match result')}</Link>
  if (profile?.participation?.state === 'wait_ended') return <p role="status">{t('直近の待機が終了しました。', 'Your latest wait has ended.')}</p>
}

export function GameScreen({ resultRoute = false }: { resultRoute?: boolean }) {
  const { target = '' } = useParams()
  const { account, t, reason } = useSession()
  if (!/^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i.test(target)) {
    return <><PageHeading>{t('試合が見つかりません', 'Match not found')}</PageHeading><ResumeMatch /></>
  }
  if (!account) return <>
    <ScreenHeader><h1>{resultRoute ? t('試合結果', 'Match result') : t('対戦', 'Match')}</h1></ScreenHeader>
    <section className="card stack">
      <p>{reason ? t('復元後に参加状態を確認できます。', 'Recover the account to continue.') : t('本人の参加状態を確認しています。', 'Checking your participation.')}</p>
      <Link to="/recover">{t('復元キーで引き継ぐ', 'Recover with a key')}</Link>
      {(!resultRoute || reason === 'auth_required') && <Link to="/">{t('トップへ戻る', 'Return home')}</Link>}
    </section>
  </>
  return <Game key={account.scope + '/' + target} owner={account} target={target} resultRoute={resultRoute} />
}

function Game({ owner, target, resultRoute }: { owner: Owner; target: string; resultRoute: boolean }) {
  const { api, language, t, clearAccount, refreshAccount } = useSession()
  const [view, setView] = useState<GameView>(initialView)
  const service = useRef<GameConnection | null>(null)
  const navigate = useNavigate()
  const location = useLocation()
  const origin = typeof location.state?.origin === 'string' ? location.state.origin : '/watch'
  const [rules, setRules] = useState(false)
  const rejoin = useAdmission()
  const play = view.active
  const profile = owner.profile
  const phaseKey = playScope(owner.scope, play)
  const bindingGeneration = profile.bindingGeneration
  const scope = owner.scope

  useEffect(() => {
    const controller = new GameConnection(api, scope, bindingGeneration, target, resultRoute, setView, reason => {
      clearAccount(reason)
      if (reason === 'stale_binding') void refreshAccount().catch(() => undefined)
    })
    service.current = controller
    controller.start()
    return () => { controller.stop(); service.current = null }
  }, [api, bindingGeneration, clearAccount, refreshAccount, resultRoute, scope, target])

  const refresh = useCallback(() => { void service.current?.refresh() }, [])
  const confirmState = useCallback(() => { void service.current?.confirmState() }, [])
  const canDepart = (expected: Participation, generation: number) => service.current?.canChange(expected, generation) ?? false
  const reading = useClock(view.snapshot?.serverTime, play?.deadlineAt ?? view.result?.rematch?.deadlineAt, view.receivedAt, refresh)

  const nextMatch = view.result?.rematch?.nextMatchId
  const finishedId = view.result?.matchId
  const matchId = play?.matchId
  useEffect(() => {
    if (nextMatch && view.snapshot?.participation.matchId === nextMatch && view.snapshot.participation.id) {
      navigate('/play/' + nextMatch, { replace: true, state: { origin } })
    } else if (!resultRoute && finishedId) {
      navigate('/results/' + finishedId, { replace: true, state: { origin } })
    } else if (!resultRoute && matchId && matchId !== target) {
      navigate('/play/' + matchId, { replace: true, state: { origin } })
    }
  }, [finishedId, matchId, navigate, nextMatch, origin, resultRoute, target, view.snapshot])

  const spectator = play?.role === 'spectator'
  const heading = play?.state === 'setup' && !spectator ? t('秘密の数字設定', 'Set your secret')
    : play?.state === 'waiting_room' && !spectator ? t('ルーム待機', 'Room waiting')
    : play?.state === 'waiting_random' ? t('相手を探しています', 'Finding an opponent')
    : spectator ? t('観戦', 'Spectating')
    : t('対戦', 'Match')

  if (view.result) return <ResultView view={view} owner={owner} origin={origin} refresh={confirmState} reading={reading} />
  if (!play || view.checkingResult) return <>
    {resultRoute || view.checkingResult ? <ScreenHeader><h1>{t('試合結果', 'Match result')}</h1></ScreenHeader> : <PageHeading>{heading}</PageHeading>}
    <section className="card stack">
      <Notice reason={view.reason} language={language} />
      {!view.snapshot && !view.reason && <Busy t={t} />}
      {view.ready && !view.checkingResult && !view.spectatorTarget &&
        view.snapshot?.participation.state === 'none' && <Notice reason="not_found" language={language} />}
      {view.checkingResult && <Notice reason="unconfirmed" language={language} />}
      {view.snapshot?.participation.state === 'wait_ended' && <p>{view.snapshot.participation.endReason === 'cancelled'
        ? t('待機を取り消しました。', 'Waiting was cancelled.') : t('待機期限が終了しました。', 'The wait has ended.')}</p>}
      {view.snapshot?.participation.id && <Link className="button" to={'/play/' + view.snapshot.participation.id}>{t('参加中の画面へ', 'Open current participation')}</Link>}
      {!view.ready && <button onClick={refresh}>{t('再取得', 'Refresh')}</button>}
      {view.spectatorTarget && !view.checkingResult && <>
        <p>{t('観戦枠が解放されました。空きがあれば同じ試合を観戦できます。', 'Your spectator seat was released. You can rejoin if a seat is available.')}</p>
        <Notice reason={rejoin.reason} language={language} />
        <button disabled={!view.ready || rejoin.busy} onClick={() => {
          const target = view.spectatorTarget!
          const options = target.code ? { code: target.code } : { matchId: target.matchId }
          void rejoin.join('join_spectator', options, origin).then(refresh)
        }}>{t('観戦する', 'Spectate')}</button>
      </>}
      {(!resultRoute && !view.checkingResult || ['not_found', 'forbidden'].includes(view.reason)) &&
        <Link to={origin === '/watch' && !spectator ? '/' : origin}>{t('戻る', 'Back')}</Link>}
    </section>
  </>

  const local = play.players?.find(player => player.nameEn === profile.publicUserId)?.slot ?? 1
  const ownTurn = play.turnSlot === local
  const duration = play.state === 'setup' ? 60 : play.state === 'playing' ? 90 : play.state === 'waiting_room' ? 600 : 300
  const enabled = view.ready && !view.pending && reading?.seconds !== 0 && !playChangesBlocked(play)
  const status = playChangesBlocked(play) || reading?.seconds === 0 ? t('結果確認中', 'Checking result')
    : play.state === 'setup' ? t('設定期限まで', 'Setup time remaining')
    : play.state !== 'playing' ? t('相手の参加待ち', 'Waiting for an opponent')
    : spectator ? play.turnSlot === 1 ? t('先攻の手番', 'First player’s turn') : t('後攻の手番', 'Second player’s turn')
    : ownTurn ? t('あなたの手番', 'Your turn') : t('相手の手番', 'Opponent’s turn')
  const final = !play.finalTurn ? '' : spectator ? t('後攻の最終手番です。正解すると引き分けです。', 'Final turn for the second player. A correct guess makes it a draw.')
    : ownTurn ? t('今回正解すると引き分けになります。', 'A correct guess on this turn makes it a draw.')
    : t('正解！相手の最後の推理を待っています。', 'Correct! Waiting for your opponent’s final guess.')

  function command(name: PlayCommand, digits?: string) {
    if (!play?.matchId || !view.snapshot || !enabled) return
    const phase = name === 'set_secret' || name === 'cancel_setup' ? 'setup' : 'playing'
    if (phase !== play.state) return
    void service.current?.send({
      name, digits, matchId: play.matchId, operationId: crypto.randomUUID(), bindingGeneration,
      participationGeneration: view.snapshot.participationGeneration, phase, turnNo: play.turnNo,
      ...(!digits ? { confirmed: true } : {}),
    })
  }

  const mode = play.mode === 'room' ? t('ルーム対戦', 'Room match') : t('ランダム対戦', 'Random match')
  const inMatch = play.state === 'playing'
  const setting = play.state === 'setup'
  const ready = setting && !spectator && !!play.mySecret
  const opponent = play.players?.find(player => player.slot !== local)
  const host = play.players?.[0]
  const clock = <Timer reading={reading} duration={duration} label={status} />
  const matchMeta = <div className="match-meta">
    <span>{t('観戦', 'Spectators')} {play.spectators ?? 0}/5</span>
    <span role="status">{view.ready ? t('通信正常', 'Connected') : t('再接続・状態確認中', 'Reconnecting and checking state')}</span>
  </div>
  const roomWaiting = play.state === 'waiting_room'
  const waitingRoster = roomWaiting && !spectator && <div className="card waiting-roster">
    {host && <p><strong>{t('あなた', 'You')} · {language === 'ja' ? host.nameJa : host.nameEn}</strong>
      <small className="is-ready">{t('参加済み', 'Joined')}</small></p>}
    <p><strong>{t('対戦相手', 'Opponent')}</strong><small className="muted">{t('参加待ち', 'Waiting to join')}</small></p>
  </div>
  const inlineFooter = inMatch && !spectator
  const rulesButton = <button className="text-action" onClick={() => setRules(true)}>{t('遊び方', 'How to play')}</button>
  const departure = <Departure play={play} generation={view.snapshot!.participationGeneration} refresh={refresh} enabled={enabled}
    busy={!!view.pending} origin={origin} command={command} canDepart={canDepart} />

  return <>
    <ScreenHeader context={<div className="screen-context"><span>{mode}</span>{inMatch && matchMeta}</div>}><h1>{heading}</h1></ScreenHeader>
    {inMatch && play.players && <Players players={play.players} spectator={spectator} local={local} active={play.turnSlot} />}
    {setting && !spectator && !ready && opponent && <section className="card setup-opponent">
      <div className="match-meta"><span>{t('対戦相手', 'Opponent')}</span>
        {opponent.rating !== undefined && <span>{t('レート', 'Rating')} {opponent.rating}</span>}</div>
      <strong>{language === 'ja' ? opponent.nameJa : opponent.nameEn}</strong>
      <small className={opponent.ready ? 'is-ready' : 'muted'}>{opponent.ready ? t('✓ 設定完了', '✓ Ready') : t('設定中', 'Setting digits')}</small>
    </section>}
    {spectator && !inMatch && play.players && <Players players={play.players} spectator />}
    {play.state === 'waiting_random' && reading ? <section className="clock-panel waiting-clock">
      <h2>{t('対戦相手を探しています', 'Finding an opponent')}</h2>
      <Timer reading={reading} duration={duration} label={t('待機期限まで', 'Time to find an opponent')} />
      <p className="muted">{t('相手が見つかると自動的に対戦準備へ進みます。', 'Setup starts automatically when an opponent joins.')}</p>
    </section> : clock}
    {final && <p className="info" role="status">{final}</p>}
    {ready && <section className="card stack setup-ready">
      <span className="is-ready ready-check" aria-hidden="true">✓</span>
      <h2>{t('設定完了', 'Ready')}</h2>
      <small className="muted">{t('あなたの秘密の数字', 'Your secret number')}</small>
      <Digits value={play.mySecret ?? ''} label={t('確定した秘密の数字', 'Confirmed secret number')} />
      <small className="muted">{t('確定済み・変更不可', 'Confirmed and locked')}</small>
    </section>}
    {setting && (ready || spectator) && play.players && <div className="card waiting-roster">
      {play.players.map(player => <p key={player.slot}><strong>{!spectator && player.slot === local
        ? t('あなた', 'You') : language === 'ja' ? player.nameJa : player.nameEn}</strong>
        <small className={player.ready ? 'is-ready' : 'muted'}>{player.ready ? t('✓ 設定完了', '✓ Ready') : t('設定中', 'Setting digits')}</small></p>)}
    </div>}
    {ready && <div className="info center">
      {opponent && !opponent.ready && <strong>{t('相手の設定完了を待っています', 'Waiting for your opponent')}</strong>}
      <p className="muted">{t('両者が設定を完了すると自動で対戦が始まります。', 'The match starts automatically when both players are ready.')}</p>
    </div>}
    {!spectator && inMatch && play.mySecret && <div className="secret-line">
      <small className="muted">{t('あなたの秘密の数字', 'Your secret number')}</small>
      <Digits value={play.mySecret} label={t('確定した秘密の数字', 'Confirmed secret number')} />
    </div>}
    {!inMatch && <div className="phase-meta">{matchMeta}</div>}
    <Notice reason={view.reason} language={language} />
    {!view.ready && <button onClick={refresh}>{t('再取得', 'Refresh')}</button>}
    {play.code && roomWaiting && !spectator ? <InviteLinks code={play.code}>{waitingRoster}</InviteLinks> : waitingRoster}
    {play.state === 'waiting_random' && <>
      <div className="card waiting-profile"><strong>{language === 'ja' ? profile.nameJa : profile.publicUserId}</strong>
        <WaitingRating /></div>
      <p className="info">{t('ランダム対戦は公開観戦の対象です。結果はレート・ランキングに反映されます。', 'Random matches can be watched publicly. Results count toward ratings and rankings.')}</p>
    </>}
    <div className="game-layout">
      {inMatch && <History history={view.history} left={spectator ? 1 : local} spectator={spectator} />}
      {!spectator && phaseKey && (inMatch || !play.mySecret) && <DraftPad key={phaseKey} scope={phaseKey} view={view}
        setup={setting} turn={ownTurn} enabled={enabled} command={command} />}
    </div>
    {spectator && inMatch && <p className="card muted center">{t('秘密の数字は有効試合終了後に公開されます。', 'Secret numbers are revealed after a valid match ends.')}</p>}
    <div className={inlineFooter ? 'game-footer game-footer-inline' : 'game-footer'}>
      {inlineFooter && rulesButton}
      {departure}
      {!inlineFooter && rulesButton}
    </div>
    {rules && <Dialog title={t('遊び方', 'How to play')} t={t} close={() => setRules(false)}><RulesBody /></Dialog>}
  </>
}

function DraftPad({ scope, view, setup, turn, enabled, command }: {
  scope: string; view: GameView; setup: boolean; turn: boolean; enabled: boolean;
  command: (name: PlayCommand, digits?: string) => void;
}) {
  const [draft, setDraft] = useState<Draft>(() => readDraft(tabValue(draftKey), scope))
  const [submitted, setSubmitted] = useState<string>()
  const { t } = useSession()
  const [previous, setPrevious] = useState(view.accepted)
  if (view.accepted !== previous) {
    setPrevious(view.accepted)
    if (view.accepted) {
      const confirmed = view.accepted.digits
      setDraft(current => !confirmed || current.input === confirmed ? { ...current, input: '' } : current)
      setSubmitted(undefined)
    }
  }
  useEffect(() => {
    savePlayDraft(scope, view.pending?.name === 'set_secret' ? { ...draft, input: '' } : draft)
  }, [draft, scope, view.pending])
  return <>
    <Pad draft={draft} update={setDraft} setup={setup} waiting={!setup && !turn}
      enabled={enabled && (setup || turn)} blocked={setup && !!view.pending} submit={() => {
        setSubmitted(draft.input)
        command(setup ? 'set_secret' : 'submit_guess', draft.input)
      }} />
    {submitted && view.pending && <Busy t={t} />}
  </>
}

function WaitingRating() {
  const { t } = useSession()
  const rating = useStats('random').data?.value?.rating
  if (rating === undefined) return null
  return <div className="match-meta"><span>{t('現在のレート', 'Current rating')}</span><strong>{rating}</strong></div>
}

function InviteLinks({ code, children }: { code: string; children: ReactNode }) {
  const { t } = useSession()
  const [copied, setCopied] = useState('')
  function copy(value: string, kind: string) {
    void navigator.clipboard?.writeText(value).then(() => setCopied(kind), () => setCopied(''))
  }
  const links = (['play', 'watch'] as const).map(kind => {
    const url = new URL(window.location.href)
    url.hash = `/rooms/${code}/${kind}`
    return {
      kind, url: url.href,
      label: kind === 'play' ? t('対戦用招待URL', 'Player invitation link') : t('観戦用招待URL', 'Spectator invitation link'),
      action: kind === 'play' ? t('対戦用URLをコピー', 'Copy player invitation link') : t('観戦用URLをコピー', 'Copy spectator invitation link'),
    }
  })
  return <>
    <section className="card stack room-code-card">
      <span className="muted">{t('ルームコード', 'Room code')}</span><strong className="room-code">{code}</strong>
      <button className="prominent" onClick={() => copy(code, 'code')}>{copied === 'code' ? t('コピー済み', 'Copied') : t('コードをコピー', 'Copy code')}</button>
    </section>
    {children}
    <div className="stack">
      {links.map(({ kind, url, action }) => <button key={kind} className={kind === 'play' ? 'primary' : 'prominent'}
        onClick={() => copy(url, kind)}>{copied === kind ? t('コピー済み', 'Copied') : action}</button>)}
      <details className="invite-details">
        <summary>{t('招待URLを表示', 'Show invitation links')}</summary>
        <div className="stack">
          {links.map(({ kind, label, url }) => <label key={kind}>{label}<input readOnly value={url} /></label>)}
        </div>
      </details>
    </div>
  </>
}

type DepartureKind = 'leave_spectator' | 'cancel_wait' | 'cancel_setup' | 'forfeit'
type DepartureRequest = { kind: DepartureKind; expected: Participation; generation: number }

function Departure({ play, generation, refresh, enabled, busy, origin, command, canDepart }: {
  play: Participation; generation: number; refresh: () => void; enabled: boolean; busy: boolean; origin: string;
  command: (name: PlayCommand) => void; canDepart: (expected: Participation, generation: number) => boolean;
}) {
  const { api, account, t, language, refreshAccount } = useSession()
  const navigate = useNavigate()
  const action = useAction()
  const [confirm, setConfirm] = useState<DepartureRequest>()
  const request = useRef<{ generation: number; id: string } | undefined>(undefined)
  const watcher = play.role === 'spectator'
  const kind: DepartureKind = watcher ? 'leave_spectator' : play.waitId ? 'cancel_wait'
    : play.state === 'setup' ? 'cancel_setup' : 'forfeit'
  const labels = {
    leave_spectator: t('観戦を終了', 'Leave spectating'),
    cancel_wait: t('待機をキャンセル', 'Cancel waiting'),
    cancel_setup: t('設定をキャンセル', 'Cancel setup'),
    forfeit: t('棄権する', 'Forfeit'),
  }
  const confirmationReady = confirm && enabled && generation === confirm.generation && kind === confirm.kind
    && play.id === confirm.expected.id && play.matchId === confirm.expected.matchId && play.waitId === confirm.expected.waitId

  async function leave(departure: DepartureRequest) {
    const { kind, expected, generation } = departure
    if (!account || !canDepart(expected, generation)) return
    if (kind === 'cancel_setup' || kind === 'forfeit') {
      command(kind)
      setConfirm(undefined)
      return
    }
    if (request.current?.generation !== generation) request.current = { generation, id: crypto.randomUUID() }
    const payload = { bindingGeneration: account.profile.bindingGeneration, participationGeneration: generation,
      operationId: request.current.id }
    try {
      if (kind === 'leave_spectator') checked(await api.rpc(kind, { ...payload, participationId: expected.id }))
      else checked(await api.rpc(kind, { ...payload, waitId: expected.waitId, confirmed: true }))
      await refreshAccount()
      navigate(kind === 'leave_spectator' ? origin : '/', { replace: true })
    } catch (error) { refresh(); throw error }
  }

  return <div className="stack">
    <button className={watcher ? 'prominent' : 'danger'} disabled={action.busy || busy || !enabled} onClick={() => {
      const departure = { kind, expected: play, generation }
      if (watcher) void action.run(() => leave(departure))
      else setConfirm(departure)
    }}>{labels[kind]}</button>
    {!confirm && <Notice reason={action.reason} language={language} />}
    {confirm && <Confirm title={labels[confirm.kind]} t={t} busy={action.busy} disabled={!confirmationReady}
      close={() => setConfirm(undefined)} confirm={() => void action.run(() => leave(confirm))}>
      <p>{confirm.kind === 'cancel_wait' ? t('相手の参加を待つのをやめます。', 'This ends your wait for an opponent.')
        : confirm.kind === 'cancel_setup' ? t('この試合は不成立になります。', 'This match will end without starting.')
        : confirm.expected.mode === 'random'
          ? t('棄権は敗北となり、レートと戦績に反映されます。', 'Forfeiting counts as a loss and affects your rating and stats.')
          : t('棄権すると敗北になります。', 'Forfeiting counts as a loss.')}</p>
      {!confirmationReady && !action.busy && <Notice reason={!enabled ? 'unconfirmed' : 'stale_state'} language={language} />}
      <Notice reason={action.reason} language={language} />
    </Confirm>}
  </div>
}

const endReasons: Record<string, [string, string]> = {
  solved: ['少ない推理回数で正解しました。', 'The winner solved the number in fewer guesses.'],
  draw: ['同じ回数で正解しました。', 'Both players solved their numbers in the same number of guesses.'],
  forfeit: ['棄権による終了です。', 'The match ended by forfeit.'],
  turn_timeout: ['手番の時間切れです。', 'A player ran out of turn time.'],
  setup_timeout: ['秘密の数字の設定が時間切れになりました。', 'Setup time ran out.'],
  setup_cancelled: ['秘密の数字の設定がキャンセルされました。', 'Setup was cancelled.'],
  system_failure: ['システム障害により終了しました。', 'The match ended because of a service issue.'],
}

function ResultView({ view, owner, origin, refresh, reading }: {
  view: GameView; owner: Owner; origin: string; refresh: () => void; reading: ReturnType<typeof useClock>;
}) {
  const { api, t, language } = useSession()
  const result = view.result!
  const navigate = useNavigate()
  const admission = useAdmission()
  const action = useAction()
  const pending = useRef<{ name: string; payload: Payload } | null>(null)
  const offer = result.rematch
  const local = result.players?.find(player => player.nameEn === owner.profile.publicUserId)?.slot ?? offer?.mySlot
  const spectator = !local && !result.settlement && (result.state === 'finished' || !result.mode)
  const valid = result.state === 'finished'
  const title = result.state === 'void' ? t('無効試合', 'Void match') : result.state === 'not_started' ? t('試合不成立', 'Match did not start')
    : !result.winnerSlot ? t('引き分け', 'Draw') : spectator ? (result.winnerSlot === 1 ? t('先攻の勝利', 'First player wins') : t('後攻の勝利', 'Second player wins'))
    : local === result.winnerSlot ? t('勝利', 'Win') : t('敗北', 'Loss')
  const tone = !valid || !result.winnerSlot ? 'neutral-result' : !spectator && result.winnerSlot !== local ? 'loss' : 'win'
  const details = resultDetails(result, spectator)
  const delta = details.settlement?.ratingDelta
  const deltaDirection = delta === undefined ? undefined : delta > 0 ? 'increase' : delta < 0 ? 'decrease' : 'unchanged'
  const deltaLabel = delta === undefined ? '' : delta > 0 ? `+${delta}` : delta < 0 ? `−${Math.abs(delta)}` : '±0'
  const choices = resultActions(result, spectator)
  const desired = offer?.mySlot === 1 ? offer.firstWants : offer?.secondWants
  const enabled = view.ready && reading?.seconds !== 0 && !action.busy
  const leaving = choices.rematch || choices.continueWatching
  const reason = endReasons[result.endReason ?? '']
  const myOutcome = local && (result.endReason === 'forfeit' || result.endReason === 'turn_timeout')
    ? result.winnerSlot === local ? t('相手の', 'Opponent: ') : t('あなたの', 'You: ') : ''

  async function rematch(name: 'set_rematch_intent' | 'set_watch_continuation' | 'close_rematch', wants?: boolean, exit?: string) {
    if (!enabled) return
    const stored = pending.current
    const payload: Payload = stored?.name === name && stored.payload.wants === wants ? stored.payload : {
      bindingGeneration: owner.profile.bindingGeneration, matchId: result.matchId, operationId: crypto.randomUUID(), wants,
      ...(name === 'set_watch_continuation' && wants ? { connectionId: crypto.randomUUID() } : {}),
    }
    pending.current = { name, payload }
    try {
      const reply = checked(await api.rpc<typeof name, Pick<MatchResult, 'rematch'>>(name, payload))
      if (exit && (!reply.rematch || (reply.rematch.status === 'open'
        && (name === 'close_rematch' || reply.rematch.watchId)))) throw new ApiError('unconfirmed')
      pending.current = null
      if (reply.rematch?.watchId && typeof payload.connectionId === 'string') putSpectatorConnection(owner.scope, reply.rematch.watchId, payload.connectionId)
      if (exit) navigate(exit, { replace: true })
    } catch (error) {
      if (!['network', 'unavailable', 'unconfirmed'].includes(reasonOf(error))) pending.current = null
      throw error
    } finally { refresh() }
  }

  const leave = (destination: string) => void action.run(() => choices.rematch
    ? rematch('close_rematch', undefined, destination)
    : rematch('set_watch_continuation', false, destination))

  return <>
    <ScreenHeader context={result.mode && <div className="screen-context">{result.mode === 'room'
      ? t('ルーム対戦', 'Room match') : t('ランダム対戦', 'Random match')}</div>}>
      <h1>{t('試合結果', 'Match result')}</h1>
    </ScreenHeader>
    <section className={`card stack result-summary ${tone}`}>
      {tone === 'win' && <Icon name="trophy" />}
      <h2>{title}</h2>
      {reason && <p>{myOutcome}{t(...reason)}</p>}
      {!valid && <p>{t('戦績への影響はありません。', 'Your stats stay the same.')}</p>}
    </section>
    {valid && result.players && <section className="card stack">
      <h2>{t('答え合わせ', 'The answers')}</h2>
      <ResultPlayers result={result} local={local} spectator={spectator} />
    </section>}
    {valid && !spectator && <section className="card stack result-rating">
      {result.mode === 'room' ? <p>{t('ルーム対戦ではレートは変動しません。', 'Room matches leave your rating unchanged.')}</p>
        : details.settlement ? <>
          <h2>{t('レート', 'Rating')}</h2>
          <div className="rating-change">
            <span><span className="sr-only">{t('試合前', 'Before')} </span>{details.settlement.ratingBefore}</span>
            <b data-direction={deltaDirection}><span className="sr-only">{t('変動', 'Change')} </span>{deltaLabel}</b>
            <span aria-hidden="true">→</span>
            <strong><span className="sr-only">{t('試合後', 'After')} </span>{details.settlement.ratingAfter}</strong>
          </div>
          {(details.settlement.matches ?? 0) <= 5 && <>
            <p className="muted">{t('正式ランキングまで', 'Official ranking progress')} {details.settlement.matches}/5</p>
            <Progress label={t('正式ランキングまでの試合数', 'Matches toward the official ranking')} value={details.settlement.matches ?? 0} max={5} />
          </>}
          {details.settlement.becameOfficial && <p>{t('正式ランキングの掲載対象になりました。', 'You are eligible for the official ranking.')}</p>}
        </> : <Notice reason="unconfirmed" language={language} />}
    </section>}
    {valid && !spectator && !!details.settlement?.best?.length && <section className="notice result-best">
      <h2>{t('自己ベスト更新！', 'Personal best!')}</h2>
      {details.settlement.best.map(best => <p key={best}>{best === 'rating'
        ? t('最高レートを更新', 'New highest rating') : best === 'streak' ? t('最多連勝を更新', 'New longest winning streak')
          : t('最少推理回数を記録', 'Personal best for fewest guesses')}</p>)}
    </section>}
    {valid && result.players && <details className="result-history">
      <summary>{t('推理履歴を見る', 'View guess history')}</summary>
      <History history={view.history} left={spectator ? 1 : local ?? 1} spectator={spectator} fixed />
    </details>}
    {offer?.status === 'open' && (choices.rematch || choices.continueWatching) && <section className="card stack">
      <h2>{t('ルーム再対戦', 'Room rematch')}</h2>
      <Timer reading={reading} duration={300} label={t('受付終了まで', 'Time to request a rematch')} />
      <p>{t('先攻', 'First')} {offer.firstWants ? '✓' : '–'} · {t('後攻', 'Second')} {offer.secondWants ? '✓' : '–'}</p>
      {choices.rematch && <button className="primary" disabled={!enabled}
        onClick={() => void action.run(() => rematch('set_rematch_intent', !desired))}>{desired ? t('希望を取り消す', 'Withdraw request') : t('再対戦を希望', 'Request rematch')}</button>}
      {choices.continueWatching && <>
        <p>{t('両者が再対戦を希望し、観戦枠が空いていれば自動で観戦を続けます。', 'Spectating will continue if both players request a rematch and a spectator seat is available.')}</p>
        <button className="primary" disabled={!enabled}
          onClick={() => void action.run(() => rematch('set_watch_continuation', !offer.watchWants))}>{offer.watchWants ? t('観戦継続を取り消す', 'Cancel continuation') : t('観戦を続ける', 'Continue spectating')}</button>
      </>}
    </section>}
    {(offer?.status === 'full' || offer?.status === 'unavailable' || offer?.watchStatus === 'full') && <Notice reason={offer.status === 'unavailable' ? 'unavailable' : 'full'} language={language} />}
    {(offer?.status === 'expired' || offer?.status === 'closed') && <p>{t('再対戦の受付は終了しました。', 'The rematch offer has ended.')}</p>}
    <Notice reason={action.reason || admission.reason || view.reason} language={language} />
    {(action.busy || admission.busy) && <Busy t={t} />}
    {!view.ready && <button onClick={refresh}>{t('再取得', 'Refresh')}</button>}
    {choices.nextRandom && <button className="primary" disabled={!view.ready || admission.busy}
      onClick={() => void admission.join('join_random', { resultId: result.matchId })}>{t('次の対戦相手を探す', 'Find next opponent')}</button>}
    {spectator && offer?.watchRetryCode && <button disabled={!view.ready || admission.busy}
      onClick={() => void admission.join('join_spectator', { code: offer.watchRetryCode }, origin).then(refresh)}>
      {t('観戦する', 'Spectate')}</button>}
    {choices.continueWatching
      ? <button disabled={!enabled} onClick={() => leave(origin)}>{t('観戦を終了', 'Leave spectating')}</button>
      : spectator && <Link className="button" to={origin}>{t('観戦一覧・招待へ', 'Back to spectating')}</Link>}
    {leaving ? <button disabled={!enabled} onClick={() => leave('/')}>{t('トップへ戻る', 'Return home')}</button>
      : <Link className="button prominent" to="/">{t('トップへ戻る', 'Return home')}</Link>}
    {!spectator && <Link className="text-link" to="/rankings">{t('ランキングを見る', 'View rankings')}</Link>}
  </>
}

function ResultPlayers({ result, local, spectator }: { result: MatchResult; local?: Slot; spectator: boolean }) {
  const { t, language } = useSession()
  const players = local === 2 ? [...(result.players ?? [])].reverse() : result.players ?? []
  return <div className="grid player-grid result-players">{players.map((player, index) => <div key={player.slot} className="player" data-emphasis={index === 0}>
    <small>{!spectator && player.slot === local ? t('あなた', 'You') + ' · ' : !spectator ? t('相手', 'Opponent') + ' · ' : ''}{player.slot === 1 ? t('先攻', 'First') : t('後攻', 'Second')}</small>
    <strong>{language === 'ja' ? player.nameJa : player.nameEn}</strong>
    <Digits value={player.digits ?? ''} label={t('秘密の数字', 'Secret number')} />
    <small className={player.solved ? 'is-ready' : undefined}>{t('推理回数', 'Guesses')} {player.attempts} · {player.solved ? t('正解', 'Solved') : t('未正解', 'Unsolved')}</small>
  </div>)}</div>
}
