import { useCallback, useEffect, useRef, useState } from 'react'
import { Link, useLocation } from 'react-router'
import { checked, reasonOf } from '../lib/api'
import type { Mode } from '../lib/game'
import {
  appendRankPage, categories, formatWinRate, monthLabel, rankSections,
  type MyRank, type PersonalStats, type RankCategory, type RankPage, type RankRow,
} from '../lib/rankings'
import { IdentityCard, KeyIssue } from './IdentityScreens'
import { ResumeMatch } from './GameScreen'
import { useSession } from './session'
import { Busy, Notice, PageHeading, Progress } from './ui'
import { useStats } from './useStats'

const labels: Record<RankCategory, [string, string]> = {
  official_elo: ['正式レート', 'Official Elo'],
  provisional_elo: ['暫定レート', 'Provisional Elo'],
  longest_streak: ['歴代最多連勝', 'Longest win streak'],
  monthly_wins: ['月間勝利数', 'Monthly wins'],
}

export function Rankings() {
  const { t } = useSession()
  const rating = useStats('random').data?.value?.rating
  const [category, setCategory] = useState<RankCategory>('official_elo')
  return <>
    <PageHeading>{t('ランキング', 'Rankings')}</PageHeading>
    <div className="grid rank-tabs" role="group" aria-label={t('ランキングの種類', 'Ranking category')}>
      {categories.map(value => <button key={value} aria-pressed={value === category} onClick={() => setCategory(value)}>{t(...labels[value])}</button>)}
    </div>
    <RankingCategory key={category} category={category} rating={rating} />
  </>
}

function RankingCategory({ category, rating }: { category: RankCategory; rating?: number }) {
  const { api, t, language } = useSession()
  const [page, setPage] = useState<RankPage>()
  const [busy, setBusy] = useState(true)
  const [reason, setReason] = useState('')
  const request = useRef<AbortController | null>(null)
  const load = useCallback(async (previous?: RankPage) => {
    request.current?.abort()
    const current = new AbortController()
    request.current = current
    try {
      const payload = { category, ...(previous?.nextCursor ? { cursor: previous.nextCursor } : {}) }
      const response = await api.rpc<'public_rankings', RankPage>('public_rankings', payload, current.signal)
      if (current.signal.aborted) return
      const combined = previous && response.reason === 'ok' ? appendRankPage(previous, response) : null
      if (previous && (response.reason === 'stale_state' || (response.reason === 'ok' && !combined))) {
        setPage(undefined)
        const first = checked(await api.rpc<'public_rankings', RankPage>('public_rankings', { category }, current.signal))
        if (!current.signal.aborted) setPage(first)
      } else {
        setPage(combined ?? checked(response))
      }
    } catch (error) {
      if (!current.signal.aborted) setReason(reasonOf(error))
    } finally {
      if (!current.signal.aborted) setBusy(false)
    }
  }, [api, category])
  useEffect(() => {
    let active = true
    queueMicrotask(() => { if (active) void load() })
    return () => {
      active = false
      request.current?.abort()
    }
  }, [load])
  function refresh(previous?: RankPage) {
    setBusy(true)
    setReason('')
    void load(previous)
  }
  const { podium, list } = rankSections(category, page?.rows ?? [])
  return <>
    <PersonalRank category={category} revision={page?.version} month={page?.month} rating={rating} />
    <section className="stack ranking-board">
      <div className="game-title"><h2>{category === 'official_elo' ? t('正式ランキング', 'Official ranking') : t(...labels[category])}</h2>
        <button className="text-action" disabled={busy} onClick={() => refresh()}>{t('再読み込み', 'Refresh rankings')}</button></div>
      {page?.month && <p className="muted">{monthLabel(page.month, language)}</p>}
      {category === 'provisional_elo' && <p className="muted">{t('有効ランダム1〜4試合の参考レートです。5試合目で正式ランキングに移行します。', 'Provisional ratings cover 1–4 valid random matches. A fifth match moves you to the official ranking.')}</p>}
      <Notice reason={reason} language={language} />
      {busy && <Busy t={t} />}
      {page && page.rows.length === 0 && <p>{t('掲載対象者はまだいません。', 'No eligible players yet.')}</p>}
      {page && page.rows.length > 0 && podium.length > 0 && <div className="podium">
        {podium.map((rows, index) => {
          const rank = index + 1
          return <div className="podium-place" key={rank} data-rank={rank}>
            {rows.length === 0 ? <span className="muted">{t('空席', 'Vacant')}</span>
              : rows.length === 1 ? <RankPlayer row={rows[0]} />
              : <details><summary>{t(`${rows.length}人が同順位`, `${rows.length} tied`)}</summary>
                <div className="stack">{rows.map(row => <RankPlayer key={row.publicUserId} row={row} />)}</div>
                {page.nextCursor && page.rows.at(-1)?.rank === rank && <button disabled={busy} onClick={() => refresh(page)}>{t('同順位をさらに表示', 'Load more tied players')}</button>}
              </details>}
            <strong className="rank-number"><span className="sr-only">{t(`${rank}位`, `Rank ${rank}`)}</span><span aria-hidden="true">{rank}</span></strong>
          </div>
        })}
      </div>}
      {list.length > 0 && <div className="card rank-table"><table className="rank-list"><thead><tr>
        <th scope="col">{t('順位', 'Rank')}</th><th scope="col">{t('名前', 'Name')}</th><th scope="col">{t('記録', 'Score')}</th>
      </tr></thead><tbody>{list.map(row => <tr key={row.publicUserId}>
        <td>{row.rank}</td>
        <td>{language === 'ja' ? row.nameJa : row.publicUserId}
          {row.matches !== undefined && <small>{t(`${row.matches}試合`, `${row.matches} matches`)}</small>}</td>
        <td>{row.score}</td>
      </tr>)}</tbody></table></div>}
      {page && page.rows.length > 0 && <p className="muted center">{t('100位以内の同順位者は全員掲載', 'All ties within the top 100 ranks are included.')}</p>}
      {page?.nextCursor && <button disabled={busy} onClick={() => refresh(page)}>{t('続きを表示', 'Load more')}</button>}
    </section>
  </>
}

function RankPlayer({ row }: { row: RankRow }) {
  const { t, language } = useSession()
  return <div className="rank-player">
    <span>{language === 'ja' ? row.nameJa : row.publicUserId}</span>
    <strong>{row.score}</strong>
    {row.matches !== undefined && <small>{t(`${row.matches}試合`, `${row.matches} matches`)}</small>}
  </div>
}

function PersonalRank({ category, revision, month, rating }: { category: RankCategory; revision?: string; month?: string; rating?: number }) {
  const { account, api, language, t } = useSession()
  const scope = account?.profile.registered ? account.scope : undefined
  const generation = account?.profile.registered ? account.profile.bindingGeneration : undefined
  const key = scope && revision ? scope + '/' + revision : undefined
  const [result, setResult] = useState<{ key: string; value?: MyRank; reason?: string }>()
  useEffect(() => {
    if (!key || !generation) return
    const request = new AbortController()
    void api.rpc<'my_rank', MyRank>('my_rank', { bindingGeneration: generation, category }, request.signal).then(reply => {
      if (!request.signal.aborted) setResult({ key, value: checked(reply) })
    }).catch(error => {
      if (!request.signal.aborted) setResult({ key, reason: reasonOf(error) })
    })
    return () => request.abort()
  }, [api, category, generation, key])
  const data = result?.key === key ? result : undefined
  const own = data?.value && (!month || data.value.month === month) ? data.value : undefined
  return <section className="card personal-rank">
    <h2>{t('あなたの順位', 'Your rank')}</h2>
    {!scope ? <Link to="/register" state={{ returnTo: '/rankings' }}>{t('名前を登録して本人順位を確認', 'Choose a name to view your rank')}</Link>
      : data?.reason ? <Notice reason={data.reason} language={language} />
      : !own ? <Busy t={t} />
      : own.qualified && own.rank !== null ? <>
        <div className="rank-self">
          <strong>{t(`${own.rank}位`, `#${own.rank}`)}</strong>
          {rating !== undefined && (category === 'official_elo' || category === 'provisional_elo') &&
            <b><span className="sr-only">{t('現在のレート', 'Current rating')} </span>{rating}</b>}
        </div>
        {own.rank > 100 && <p>{t('公開一覧の掲載圏外', 'Outside the public ranking list')}</p>}
      </> : <p>{category === 'provisional_elo' && own.official
        ? t('正式ランキングへ移行済みです。', 'You have moved to the official ranking.')
        : t('現在、このランキングの掲載資格はありません。', 'You are not currently eligible for this ranking.')}</p>}
    {own && !own.official && (category === 'official_elo' || category === 'provisional_elo') &&
      <p>{t('正式ランキングまで', 'Official ranking progress')} {own.randomMatches}/5</p>}
  </section>
}

export function HomeRating() {
  const { t } = useSession()
  const stats = useStats('random').data?.value
  if (!stats) return null
  const progress = t('正式ランキングまで', 'Official ranking progress')
  return <div className="home-rating">
    <div className="match-meta">
      <span>{t('レート', 'Rating')} <strong>{stats.rating}</strong></span>
      <span>{stats.official ? t('正式ランキング対象', 'Official ranking eligible') : <>{stats.matches}/5 {t('試合', 'matches')}</>}</span>
    </div>
    <Progress label={progress} value={stats.matches} max={5} />
  </div>
}

export function AccountPage() {
  const { account, language, t } = useSession()
  const location = useLocation()
  const [mode, setMode] = useState<Mode>('random')
  const { data, retry } = useStats(mode)
  return <>
    <PageHeading>{t('マイページ', 'My page')}</PageHeading>
    {location.state?.restored && <p className="info" role="status">{t('アカウントを引き継ぎました。', 'Account recovered.')}</p>}
    <ResumeMatch />
    <IdentityCard returnTo="/me" profile>
      {account?.profile.registered && language === 'ja' && <span className="muted">{account.profile.publicUserId}</span>}
    </IdentityCard>
    {account?.profile.registered && <>
      <div className="grid segments" role="group" aria-label={t('対戦方式', 'Match type')}>
        <button aria-pressed={mode === 'random'} onClick={() => setMode('random')}>{t('ランダム対戦', 'Random matches')}</button>
        <button aria-pressed={mode === 'room'} onClick={() => setMode('room')}>{t('ルーム対戦', 'Room matches')}</button>
      </div>
      {data?.value ? <Stats stats={data.value} mode={mode} /> : data?.reason ? <section className="card stack">
        <Notice reason={data.reason} language={language} /><button onClick={retry}>{t('再取得', 'Refresh')}</button>
      </section> : <Busy t={t} />}
    </>}
    <section className="card account-actions">
      <h2>{t('アカウント管理', 'Account recovery')}</h2>
      <KeyIssue />
      <Link className="button" to="/recover">{t('復元キーで引き継ぐ', 'Recover with a key')}</Link>
    </section>
  </>
}

function Stats({ stats, mode }: { stats: PersonalStats; mode: Mode }) {
  const { t, language } = useSession()
  const outcomes = [
    [t('勝利', 'Wins'), stats.wins], [t('敗北', 'Losses'), stats.losses], [t('引き分け', 'Draws'), stats.draws],
  ] as const
  const records = [
    [t('現在の連勝', 'Current streak'), stats.currentStreak],
    [t('歴代最多連勝', 'Longest streak'), stats.longestStreak],
    [t('今月の勝利数', 'Wins this month'), stats.monthlyWins],
    [t('最少推理回数', 'Fewest guesses'), stats.bestAttempts ?? '―'],
  ] as const
  return <>
    {mode === 'random' && <section className="card stack account-rating">
      <dl className="grid">
        <div><dt>{t('現在のレート', 'Current rating')}</dt><dd>{stats.rating ?? 1500}</dd></div>
        <div><dt>{t('最高レート', 'Highest rating')}</dt><dd>{stats.highestRating ?? 1500}</dd></div>
      </dl>
      <dl className="stat-line"><div>
        <dt>{stats.official ? t('正式順位', 'Official rank') : t('暫定順位', 'Provisional rank')}</dt>
        <dd>{(stats.official ? stats.officialRank : stats.provisionalRank) ?? '―'}</dd>
      </div></dl>
      {!stats.official && <>
        <p className="muted">{t('正式ランキングまで', 'Official ranking progress')} {stats.matches}/5</p>
        <Progress label={t('正式ランキングまでの試合数', 'Matches toward the official ranking')} value={stats.matches} max={5} />
      </>}
    </section>}
    <section className="card stack match-stats">
      <div className="game-title"><h2>{t('本人戦績', 'Your stats')}</h2>
        <dl className="stat-total"><div><dt>{t('有効対戦数', 'Valid matches')}</dt><dd>{stats.matches}</dd></div></dl>
      </div>
      {stats.matches === 0 && <p>{t('有効対戦はまだありません。', 'No valid matches yet.')}</p>}
      <dl className="outcome-stats">{outcomes.map(([label, value]) => <div key={label}><dt>{label}</dt><dd>{value}</dd></div>)}</dl>
      <dl className="stat-line win-rate"><div><dt>{t('勝率', 'Win rate')}</dt><dd>{formatWinRate(stats.winPercentage)}</dd></div></dl>
    </section>
    <section className="card stack">
      <h2>{t('自己ベスト・記録', 'Personal records')}</h2>
      <dl className="stat-grid">{records.map(([label, value]) => <div key={label}><dt>{label}</dt><dd>{value}</dd></div>)}</dl>
      <p className="muted">{monthLabel(stats.month, language)}</p>
    </section>
  </>
}
