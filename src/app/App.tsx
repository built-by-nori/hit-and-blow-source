import { Link, Route, Routes } from 'react-router'
import type { Api } from '../lib/api'
import type { Language } from '../lib/identity'
import { IdentityCard, Recovery, Register } from './IdentityScreens'
import { SessionProvider, useSession } from './session'
import { Invite, Random, Rooms, WatchList } from './Admission'
import { GameScreen, ResumeMatch } from './GameScreen'
import { Rules } from './Rules'
import { AccountPage, HomeRating, Rankings } from './Rankings'
import { Icon, Notice, PageHeading, ScreenHeader } from './ui'

function Home() {
  const { t } = useSession()
  return <>
    <ScreenHeader><span className="home-label">Online game</span></ScreenHeader>
    <section className="card hero">
      <div className="hero-digits" aria-hidden="true"><span>?</span><span>?</span><span>?</span></div>
      <h1>{t('ヒット＆ブロー', 'Bulls and Cows')}</h1>
      <p>{t('数字当て対戦ゲーム', 'Online Number Duel')}</p>
      <p className="muted">{t('相手の秘密の数字を見破ろう！', 'Crack your opponent’s secret code!')}</p>
    </section>
    <IdentityCard><HomeRating /></IdentityCard>
    <ResumeMatch />
    <nav className="stack home-nav" aria-label={t('対戦と観戦', 'Play and spectate')}>
      <Link className="button primary" to="/random">{t('ランダム対戦', 'Random match')}</Link>
      <Link className="button prominent" to="/rooms">{t('ルーム対戦', 'Room match')}</Link>
      <div className="grid">
        <Link className="button" to="/watch"><Icon name="eye" />{t('観戦する', 'Spectate')}</Link>
        <Link className="button" to="/rankings"><Icon name="trophy" />{t('ランキング', 'Rankings')}</Link>
        <Link className="button" to="/me"><Icon name="person" />{t('マイページ', 'My page')}</Link>
        <Link className="button" to="/rules"><Icon name="book" />{t('遊び方', 'How to play')}</Link>
      </div>
    </nav>
    <aside className="home-notes muted">
      <p>{t('無料の個人開発ゲームです。本名・メールアドレスは不要です。混雑、サービス停止、データ消失の可能性があります。', 'A free, independently developed game. No real name or email is required. The service may be busy or unavailable, and data may be lost.')}</p>
      <p>{t('同じアカウントに戻れるよう復元キーを保管してください。復元キーはデータベースのバックアップとは用途が異なります。', 'Keep your recovery key to regain access to your account. Database backups serve a separate purpose.')}</p>
    </aside>
  </>
}

function Shell() {
  const { t, language, reason } = useSession()
  return <main className="shell">
    <Notice reason={reason} language={language} />
    {reason === 'auth_required' && <Link className="button" to="/recover">{t('引き継ぎ', 'Recover account')}</Link>}
    <Routes>
      <Route path="/" element={<Home />} />
      <Route path="/rooms" element={<Rooms />} />
      <Route path="/rooms/:code/play" element={<Invite watch={false} />} />
      <Route path="/rooms/:code/watch" element={<Invite watch />} />
      <Route path="/random" element={<Random />} />
      <Route path="/watch" element={<WatchList />} />
      <Route path="/play/:target" element={<GameScreen />} />
      <Route path="/results/:target" element={<GameScreen resultRoute />} />
      <Route path="/rankings" element={<Rankings />} />
      <Route path="/rules" element={<Rules />} />
      <Route path="/register" element={<Register />} />
      <Route path="/me" element={<AccountPage />} />
      <Route path="/recover" element={<Recovery />} />
      <Route path="*" element={<>
        <PageHeading>{t('ページが見つかりません', 'Page not found')}</PageHeading>
        <Link to="/">{t('トップへ戻る', 'Return home')}</Link>
      </>} />
    </Routes>
  </main>
}

export function App({ api, initialLanguage }: { api?: Api; initialLanguage?: Language } = {}) {
  return <SessionProvider api={api} initialLanguage={initialLanguage}><Shell /></SessionProvider>
}
