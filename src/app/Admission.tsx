import { useEffect, useRef, useState } from 'react'
import { Link, useLocation, useNavigate, useParams } from 'react-router'
import { checked, reasonOf, type Payload } from '../lib/api'
import { putSpectatorConnection } from '../lib/game-connection'
import { selectedMatch, type GameSnapshot, type Player } from '../lib/game'
import { useAction } from './IdentityScreens'
import { useSession } from './session'
import { Busy, Notice, PageHeading } from './ui'

type Entrance = 'create_room' | 'join_room' | 'join_random' | 'join_spectator'
type AdmissionResponse = GameSnapshot & { resultId?: string }
export type LiveMatch = { matchId: string; startedAt: string; players: Player[]; spectators: number; spectatorLimit: number }

export function useAdmission() {
  const { api, requireAccount } = useSession()
  const navigate = useNavigate()
  const location = useLocation()
  const pending = useRef<{ key: string; operationId: string; connectionId: string; participationGeneration: number } | null>(null)
  const action = useAction()
  const [resume, setResume] = useState<string>()

  function join(name: Entrance, options: Payload = {}, origin = location.pathname) {
    return action.run(async () => {
      const { profile, scope } = await requireAccount()
      if (name !== 'join_spectator' && !profile.registered) {
        navigate('/register', { state: { returnTo: location.pathname } })
        return
      }
      const generation = profile.bindingGeneration
      const current = checked(await api.rpc<'get_participation', GameSnapshot>('get_participation', { bindingGeneration: generation }))
      setResume(current.participation.id)
      const key = JSON.stringify([scope, name, options])
      if (pending.current?.key !== key) pending.current = {
        key, operationId: crypto.randomUUID(), connectionId: crypto.randomUUID(),
        participationGeneration: current.participationGeneration,
      }
      const { operationId, connectionId, participationGeneration } = pending.current
      let result: AdmissionResponse
      try {
        result = checked(await api.rpc<Entrance, AdmissionResponse>(name, {
          ...options, operationId, bindingGeneration: generation, participationGeneration,
          ...(name === 'join_spectator' ? { connectionId } : {}),
        }))
        pending.current = null
      } catch (error) {
        if (!['network', 'unavailable'].includes(reasonOf(error))) pending.current = null
        throw error
      }
      const id = result.participation?.id
      if (name === 'join_spectator' && id) putSpectatorConnection(scope, id, connectionId)
      if (id) navigate('/play/' + (result.participation.matchId ?? id), { state: { origin } })
      else if (result.resultId) navigate('/results/' + result.resultId, { state: { origin } })
      else action.setReason('expired')
    })
  }

  return { ...action, join, resume }
}

export function normalizeCode(code: string) {
  return code.trim().toUpperCase()
}

function CodeInput({ watchOnly = false }: { watchOnly?: boolean }) {
  const { t } = useSession()
  const [value, setValue] = useState('')
  const code = normalizeCode(value)
  const valid = /^[A-HJ-KM-NP-Z2-9]{6}$/.test(code)
  const navigate = useNavigate()
  return <section className="card stack code-entry">
    <h2>{watchOnly ? t('招待されたルームを観戦', 'Watch an invited room') : t('ルームに参加する', 'Join a room')}</h2>
    <label className="muted">{t('6文字のルームコード', '6-character room code')}
      <input className="room-code" placeholder="AB3X7K" autoComplete="off" autoCapitalize="characters" maxLength={20} value={value}
        onChange={event => setValue(event.target.value)} />
    </label>
    {!watchOnly && <button className="primary" disabled={!valid} onClick={() => navigate(`/rooms/${code}/play`)}>{t('対戦する', 'Play')}</button>}
    <button className="prominent" disabled={!valid} onClick={() => navigate(`/rooms/${code}/watch`)}>{t('観戦する', 'Spectate')}</button>
  </section>
}

function Resume({ id }: { id?: string }) {
  const { t } = useSession()
  return id && <Link className="button" to={'/play/' + id}>{t('参加中の画面に戻る', 'Resume current participation')}</Link>
}

export function Rooms() {
  const { t, language } = useSession()
  const action = useAdmission()
  return <>
    <PageHeading>{t('ルーム対戦', 'Room match')}</PageHeading>
    <section className="info center">
      <h2>{t('家族や友人と対戦', 'Play with friends or family')}</h2>
      <p className="muted">{t('コード・招待URLで参加できます。', 'Join with a room code or an invitation link.')}</p>
    </section>
    <Notice reason={action.reason} language={language} />
    <Resume id={action.resume} />
    <button className="primary" disabled={action.busy} onClick={() => void action.join('create_room')}>{t('ルームを作成', 'Create a room')}</button>
    {action.busy && <Busy t={t} />}
    <CodeInput />
    <p className="muted center">{t('ルーム対戦ではレートは変動しません。', 'Room matches leave your rating unchanged.')}</p>
  </>
}

export function Invite({ watch }: { watch: boolean }) {
  const { code: segment = '' } = useParams()
  const code = normalizeCode(segment)
  const valid = /^[A-HJ-KM-NP-Z2-9]{6}$/.test(code)
  const { t, language } = useSession()
  const admission = useAdmission()
  return <>
    <PageHeading>{watch ? t('ルーム観戦', 'Watch a room') : t('ルーム対戦への招待', 'Room match invitation')}</PageHeading>
    <section className="card stack room-code-card">
      <span className="muted">{t('ルームコード', 'Room code')}</span><strong className="room-code">{code}</strong>
      {!valid && <Notice reason="invalid_input" language={language} />}
      <Notice reason={admission.reason} language={language} />
      <button className="primary" disabled={admission.busy || !valid} onClick={() => void admission.join(watch ? 'join_spectator' : 'join_room', { code })}>
        {watch ? t('観戦する', 'Spectate') : t('対戦する', 'Play')}
      </button>
      {admission.busy && <Busy t={t} />}
      <Resume id={admission.resume} />
      {!watch && admission.reason === 'full' && <Link to={`/rooms/${code}/watch`}>{t('観戦する', 'Spectate')}</Link>}
    </section>
  </>
}

export function Random() {
  const { t, language } = useSession()
  const action = useAdmission()
  return <>
    <PageHeading>{t('ランダム対戦', 'Random match')}</PageHeading>
    <section className="card stack">
      <p>{t('開始済みのランダム対戦は公開一覧から観戦できます。', 'Live random matches appear in the public spectator list.')}</p>
      <Notice reason={action.reason} language={language} />
      <Resume id={action.resume} />
      <button className="primary" disabled={action.busy} onClick={() => void action.join('join_random')}>{t('対戦相手を探す', 'Find an opponent')}</button>
      {action.busy && <Busy t={t} />}
    </section>
  </>
}

export function WatchList() {
  const { api, t, language } = useSession()
  const action = useAdmission()
  const [matches, setMatches] = useState<LiveMatch[]>()
  const [vacancies, setVacancies] = useState(false)
  const [selected, setSelected] = useState('')
  const [reason, setReason] = useState('')
  const [reload, setReload] = useState(0)
  const current = matches && selectedMatch(matches, selected)
  useEffect(() => {
    const request = new AbortController()
    let timer: ReturnType<typeof setTimeout>
    async function load() {
      try {
        const result = checked(await api.rpc<'public_live_matches', { matches: LiveMatch[] }>('public_live_matches', {
          vacanciesOnly: vacancies,
        }, request.signal))
        if (!request.signal.aborted) { setMatches(result.matches); setReason('') }
      } catch (error) {
        if (!request.signal.aborted) setReason(reasonOf(error))
      } finally {
        if (!request.signal.aborted) timer = setTimeout(() => { void load() }, 15000)
      }
    }
    void load()
    return () => { request.abort(); clearTimeout(timer) }
  }, [api, vacancies, reload])

  return <>
    <PageHeading>{t('公開試合一覧', 'Live matches')}</PageHeading>
    <section className="info">
      <div className="game-title"><h2>{t('対戦中の試合', 'Matches in progress')}</h2>
        {matches && <strong>{t(`${matches.length}件`, `${matches.length} matches`)}</strong>}</div>
      <p className="muted">{t('名前登録なしで観戦できます。', 'You can spectate without registering a name.')}</p>
    </section>
    <section className="stack">
      <label className="check"><input type="checkbox" checked={vacancies} onChange={event => setVacancies(event.target.checked)} />{t('空席のある試合のみ', 'Only matches with seats')}</label>
      <Notice reason={reason || action.reason} language={language} />
      {reason && <button onClick={() => setReload(value => value + 1)}>{t('再取得', 'Refresh')}</button>}
      {!matches && !reason && <Busy t={t} />}
      {matches?.length === 0 && <><p>{t('観戦できる公開試合はありません。', 'There are no public matches to watch.')}</p><Link to="/random">{t('対戦する', 'Play')}</Link></>}
      {matches?.map(match => {
        const full = match.spectators >= match.spectatorLimit
        const chosen = selected === match.matchId
        return <button key={match.matchId} type="button" className="match-list-row" aria-pressed={chosen}
          disabled={action.busy || full} onClick={() => setSelected(match.matchId)}>
          <span className="match-meta"><span className="live-status">● {t('対戦中', 'Live')}</span>
            <span>{t('観戦', 'Spectators')} {match.spectators}/{match.spectatorLimit}</span></span>
          <span className="grid">{match.players.map(player => <span className="player" key={player.slot} data-emphasis={player.slot === 1}>
            <small>{player.slot === 1 ? t('先攻', 'First') : t('後攻', 'Second')}</small>
            <strong>{language === 'ja' ? player.nameJa : player.nameEn}</strong>
            <small>{t('レート', 'Rating')} {player.rating ?? '―'}</small>
            {player.attempts !== undefined && <small>{t('推理回数', 'Guesses')} {player.attempts}</small>}
          </span>)}</span>
          <span className="live-action">{full ? t('満員', 'Full') : chosen ? t('選択中', 'Selected') : t('観戦する', 'Spectate')}</span>
        </button>
      })}
      {selected && <>
        {!current && <p role="status">{t('選んだ試合は満員か終了しました。', 'The selected match is full or has ended.')}</p>}
        <button className="primary" disabled={!current || action.busy} onClick={() => { if (current) void action.join('join_spectator', { matchId: current.matchId }) }}>
          {t('観戦する', 'Spectate')}
        </button>
      </>}
      <Resume id={action.resume} />
    </section>
    <CodeInput watchOnly />
  </>
}
