import { useEffect, useRef, useState, type ReactNode } from 'react'
import { Link, useLocation, useNavigate } from 'react-router'
import { checked, reasonOf, type Candidate, type Category, type Dictionary, type Profile, type RecoveryPreview, type Selection } from '../lib/api'
import type { GameProfile } from '../lib/game'
import { destination, latestRequest, recover, tabValue } from '../lib/identity'
import { useSession } from './session'
import { Busy, Confirm, Icon, Notice, PageHeading } from './ui'

export function useAction() {
  const lock = useRef(false)
  const [busy, setBusy] = useState(false)
  const [reason, setReason] = useState('')
  async function run(task: () => Promise<void>) {
    if (lock.current) return
    lock.current = true
    setBusy(true)
    setReason('')
    try {
      await task()
    } catch (error) {
      const failure = reasonOf(error)
      if (failure !== 'dismissed') setReason(failure)
    } finally {
      lock.current = false
      setBusy(false)
    }
  }
  return { busy, reason, setReason, run }
}

function sample(dictionary: Dictionary): Selection {
  const pick = (category: Category) => {
    const choices = dictionary.words.filter(word => word.category === category)
    return choices[Math.floor(Math.random() * (choices.length + Number(category === 'role')))]?.id ?? null
  }
  let selection: Selection
  do {
    selection = { adjectiveId: pick('adjective')!, animalId: pick('animal')!, roleId: pick('role') }
  } while (dictionary.prohibitedPairs.some(pair => pair.adjectiveId === selection.adjectiveId && pair.animalId === selection.animalId))
  return selection
}

export function Register() {
  const { account, requireAccount, refreshAccount, api, t, language } = useSession()
  const location = useLocation()
  const navigate = useNavigate()
  const returnTo = destination(location.state?.returnTo ?? tabValue('register-destination') ?? undefined)
  const [dictionary, setDictionary] = useState<Dictionary | null>(null)
  const [selection, setSelection] = useState<Selection | null>(null)
  const [candidate, setCandidate] = useState<Candidate | null>(null)
  const [confirmed, setConfirmed] = useState(false)
  const [fetching, setFetching] = useState(false)
  const [offer, setOffer] = useState(false)
  const action = useAction()
  const latest = useRef(latestRequest<Candidate>())
  const profile = useRef<Profile | null>(null)
  const registration = useRef<{ candidateId: string; operationId: string } | null>(null)

  useEffect(() => {
    tabValue('register-destination', returnTo)
  }, [returnTo])

  async function preview(data: Dictionary, choice: Selection, owner: Profile) {
    setSelection(choice)
    setConfirmed(false)
    setCandidate(null)
    setFetching(true)
    action.setReason('')
    try {
      const response = await latest.current(async () => checked(await api.rpc<'preview_name', Candidate>('preview_name', {
        bindingGeneration: owner.bindingGeneration, version: data.version, ...choice,
      })))
      if (response) { setCandidate(response); setFetching(false) }
    } catch (error) { action.setReason(reasonOf(error)); setFetching(false) }
  }

  async function start() {
    const current = await requireAccount()
    profile.current = current.profile
    if (current.profile.registered) return
    const data = checked(await api.rpc<'name_dictionary', Dictionary>('name_dictionary'))
    setDictionary(data)
    await preview(data, sample(data), current.profile)
  }

  function finish() {
    tabValue('register-destination', null)
    navigate(returnTo, { replace: true })
  }

  async function register() {
    if (!candidate || !confirmed || !profile.current || account?.profile.bindingGeneration !== profile.current.bindingGeneration) return
    if (registration.current?.candidateId !== candidate.candidateId) {
      registration.current = { candidateId: candidate.candidateId, operationId: crypto.randomUUID() }
    }
    const result = await api.rpc<'register_name', Profile>('register_name', {
      bindingGeneration: profile.current.bindingGeneration, ...registration.current, confirmed: true,
    })
    if (result.reason === 'ok' || result.registered) {
      await refreshAccount()
      if (result.reason === 'ok') setOffer(true)
    } else if (dictionary && selection && ['operation_conflict', 'expired', 'not_found', 'stale_state'].includes(result.reason ?? '')) {
      await preview(dictionary, selection, profile.current)
      action.setReason(result.reason ?? '')
    } else {
      checked(result)
    }
  }

  return <>
    <PageHeading>{t('ユーザー名登録', 'Choose your name')}</PageHeading>
    <section className={dictionary && !offer && !account?.profile.registered ? "stack registration" : "card stack"}>
      <Notice reason={action.reason} language={language} />
      {offer ? <>
        <h2>{t('復元キーを保管する', 'Save a recovery key')}</h2>
        <p>{t('復元キーがあれば、別の端末でも同じアカウントに戻れます。', 'A recovery key lets you use this account on another device.')}</p>
        <KeyIssue done={finish} />
        <button type="button" disabled={action.busy} onClick={finish}>{t('後で', 'Later')}</button>
      </> : account?.profile.registered ? <>
        <p>{language === 'ja' ? account.profile.nameJa : account.profile.publicUserId}</p>
        <button className="primary" onClick={finish}>{t('続ける', 'Continue')}</button>
      </> : <>
        <h2>{t('あなたの名前を作ろう', 'Create your name')}</h2>
        {!dictionary && <button className="primary" disabled={action.busy} onClick={() => void action.run(start)}>{t('名前候補を作る', 'Create a name candidate')}</button>}
        {dictionary && selection && <fieldset disabled={action.busy}>
          {candidate && <div className="name-preview" aria-live="polite"><small className="muted">{t('完成名のプレビュー', 'Name preview')}</small>
            <strong>{language === 'ja' ? candidate.nameJa : candidate.publicUserId}</strong>
            {language === 'ja' && <span className="muted">{candidate.publicUserId}</span>}</div>}
          {([
            ['adjective', 'adjectiveId', t('形容詞・感情語', 'Adjective')],
            ['animal', 'animalId', t('動物', 'Animal')],
            ['role', 'roleId', t('役割（任意）', 'Role (optional)')],
          ] as const).map(([category, property, label]) => <label key={category}>{label}
            <select value={selection[property] ?? ''} onChange={event => {
              if (profile.current) void preview(dictionary, { ...selection, [property]: event.target.value || null }, profile.current)
            }}>
              {category === 'role' && <option value="">{t('なし', 'None')}</option>}
              {dictionary.words.filter(word => word.category === category).map(word =>
                <option key={word.id} value={word.id}>{language === 'ja' ? `${word.word}（${word.ja}）` : word.word}</option>)}
            </select>
          </label>)}
          <button className="prominent" onClick={() => { if (profile.current) void preview(dictionary, sample(dictionary), profile.current) }}>{t('すべてランダム', 'Randomize all')}</button>
          {action.reason === 'network' && <button onClick={() => { if (profile.current) void preview(dictionary, selection, profile.current) }}>{t('候補を再取得', 'Retry candidate')}</button>}
          <div className="card disclosure"><strong>{t('公開される情報', 'Public information')}</strong>
            <p className="muted">{t('名前・公開用ID、ランキング対象戦績、観戦対象の試合内容を公開します。登録後は名前を変更できません。', 'Your name, public ID, ranking stats and spectatable matches are public. Your name is permanent once registered.')}</p></div>
          <label className="check"><input type="checkbox" checked={confirmed} disabled={!candidate || fetching} onChange={event => setConfirmed(event.target.checked)} />{t('公開される情報と、名前を変更できないことを確認しました。', 'I understand what is public and that I cannot change my name.')}</label>
          <button className="primary" disabled={fetching || !candidate || !confirmed} onClick={() => void action.run(register)}>{t('この名前で登録', 'Register this name')}</button>
        </fieldset>}
        {(action.busy || fetching) && <Busy t={t} />}
        <Link to="/recover">{t('復元キーで引き継ぐ', 'Recover with a key')}</Link>
      </>}
    </section>
  </>
}

export function KeyIssue({ done }: { done?: () => void }) {
  const { identityRevision } = useSession()
  return <RecoveryKeyIssue key={identityRevision} done={done} />
}

function RecoveryKeyIssue({ done }: { done?: () => void }) {
  const { requireAccount, refreshAccount, isCurrentAccount, clearAccount, api, t, language } = useSession()
  const action = useAction()
  const [confirm, setConfirm] = useState<Awaited<ReturnType<typeof requireAccount>>>()
  const [key, setKey] = useState('')
  const [copied, setCopied] = useState(false)
  const [issueStatus, setIssueStatus] = useState<'check' | 'replace' | 'issue'>()
  const lifetime = useRef<AbortController | null>(null)
  useEffect(() => {
    const controller = new AbortController()
    lifetime.current = controller
    return () => controller.abort()
  }, [])

  async function checkIssue() {
    setIssueStatus('check')
    const current = await refreshAccount()
    setIssueStatus(current.profile.hasRecoveryKey ? 'replace' : 'issue')
    return current
  }

  async function issue(owner: Awaited<ReturnType<typeof requireAccount>>, replace: boolean) {
    const signal = lifetime.current?.signal
    if (!signal || signal.aborted || !isCurrentAccount(owner.scope)) return
    setIssueStatus(undefined)
    setConfirm(undefined)
    try {
      const result = checked(await api.rpc<'issue_recovery', { key?: string }>('issue_recovery', {
        bindingGeneration: owner.profile.bindingGeneration, operationId: crypto.randomUUID(), replaceConfirmed: replace,
      }, signal))
      if (signal.aborted || !isCurrentAccount(owner.scope)) return
      if (result.key) {
        setKey(result.key)
        await refreshAccount().catch(() => setIssueStatus('check'))
      } else {
        action.setReason('unconfirmed')
        await checkIssue()
      }
    } catch (error) {
      if (signal.aborted || !isCurrentAccount(owner.scope)) return
      const reason = reasonOf(error)
      if (reason === 'auth_required' || reason === 'stale_binding') {
        clearAccount(reason)
        if (reason === 'stale_binding') void refreshAccount().catch(() => undefined)
      } else if (['network', 'unavailable', 'stale_state'].includes(reason)) {
        await checkIssue().catch(() => undefined)
      }
      throw error
    }
  }

  return <div className="stack">
    <Notice reason={action.reason} language={language} />
    {!key && issueStatus && <p role="status">{issueStatus === 'check'
      ? t('キーの発行状態を再確認してください。', 'Check whether a recovery key was issued.')
      : issueStatus === 'replace'
        ? t('有効なキーがあります。原文が手元にない場合は再発行してください。', 'There is an active key. If you did not receive or save it, replace your recovery key.')
        : t('有効なキーがありません。新しく発行できます。', 'There is no active key. You can issue one.')}</p>}
    {key ? <>
      <p>{t('この画面を閉じるとキーを再表示できません。コピーして安全な場所に保管してください。', 'Copy this key and store it somewhere safe. You can only see it on this screen.')}</p>
      <input aria-label={t('復元キー', 'Recovery key')} autoComplete="off" readOnly value={key} />
      <button onClick={() => void action.run(async () => {
        await navigator.clipboard.writeText(key)
        setCopied(true)
      })}>{copied ? t('コピーしました', 'Copied') : t('コピー', 'Copy')}</button>
      <button onClick={() => { setKey(''); setCopied(false); done?.() }}>{t('閉じる', 'Close')}</button>
    </> : <button disabled={action.busy} onClick={() => void action.run(async () => {
      if (issueStatus === 'check') { await checkIssue(); return }
      const current = await requireAccount()
      if (lifetime.current?.signal.aborted || !isCurrentAccount(current.scope)) return
      if (current.profile.hasRecoveryKey) setConfirm(current)
      else await issue(current, false)
    })}>{issueStatus === 'check' ? t('発行状態を確認', 'Check issuance status')
      : t('復元キーの発行・再発行', 'Issue or replace recovery key')}</button>}
    {confirm && <Confirm title={t('復元キーを再発行しますか？', 'Replace your recovery key?')} t={t} busy={action.busy}
      close={() => setConfirm(undefined)} confirm={() => void action.run(() => issue(confirm, true))}>
      <p>{t('再発行すると以前のキーは使えなくなります。', 'Replacing the key revokes the previous key.')}</p>
    </Confirm>}
    {action.busy && <Busy t={t} />}
  </div>
}

export function Recovery() {
  const { requireAccount, refreshAccount, clearAccount, api, t, language } = useSession()
  const navigate = useNavigate()
  const action = useAction()
  const input = useRef<HTMLInputElement>(null)
  const [preview, setPreview] = useState<RecoveryPreview | null>(null)
  const [switchConfirmed, setSwitch] = useState(false)
  const [lossConfirmed, setLoss] = useState(false)
  const command = useRef<string | null>(null)

  async function compare() {
    const { profile } = await requireAccount()
    const key = input.current?.value.trim()
    if (!key) { action.setReason('invalid_input'); return }
    const result = checked(await api.rpc<'preview_recovery', RecoveryPreview>('preview_recovery', {
      bindingGeneration: profile.bindingGeneration, key,
    }))
    if (input.current) input.current.value = ''
    setPreview(result)
    setSwitch(false)
    setLoss(false)
    command.current = null
  }

  async function apply() {
    if (!preview || !switchConfirmed || (!preview.hasRecoveryKey && !lossConfirmed)) return
    const { profile } = await requireAccount()
    command.current ??= crypto.randomUUID()
    const confirmation = {
      bindingGeneration: profile.bindingGeneration, operationId: command.current,
      challengeId: preview.challengeId, switchConfirmed: true as const, lossConfirmed,
    }
    const result = await recover<{ reason?: string; restored?: boolean; bindingGeneration?: number }>((name, payload) => name === 'bootstrap'
      ? refreshAccount().then(value => ({ ...value.profile, reason: 'ok' }))
      : api.rpc<typeof name, Profile & { restored: boolean }>(name, payload!), confirmation, clearAccount)
    checked(result)
    const active = (result as Partial<GameProfile>).participation
    navigate(active?.id ? '/play/' + (active.matchId ?? active.id) : '/me', { replace: true, state: { restored: true } })
  }

  return <>
    <PageHeading>{t('アカウントを引き継ぐ', 'Recover an account')}</PageHeading>
    <section className="card stack">
      <p>{t('このブラウザーで使うアカウントを切り替えます。元のアカウントに戻るには元のキーが必要です。', 'This switches the account used in this browser. You need the original key to switch back.')}</p>
      <Notice reason={action.reason} language={language} />
      {!preview ? <>
        <label>{t('復元キー', 'Recovery key')}<input ref={input} type="password" autoComplete="off" maxLength={68} /></label>
        <button className="primary" disabled={action.busy} onClick={() => void action.run(compare)}>{t('引き継ぎ内容を確認', 'Preview recovery')}</button>
      </> : <>
        <dl className="comparison">
          {([['current', t('現在', 'Current')], ['target', t('引き継ぎ先', 'Target')]] as const).map(([which, label]) => <div key={which}>
            <dt>{label}</dt><dd>{t('有効対戦数', 'Valid matches')} {preview[which].matches}</dd>
            {preview[which].rating !== undefined && <dd>{t('レート', 'Rating')} {preview[which].rating}</dd>}
          </div>)}
        </dl>
        {!preview.hasRecoveryKey && <KeyIssue done={() => setPreview({ ...preview, hasRecoveryKey: true })} />}
        <label className="check"><input type="checkbox" checked={switchConfirmed} onChange={event => setSwitch(event.target.checked)} />{t('アカウント切替を理解しました。', 'I understand that my active account will change.')}</label>
        {!preview.hasRecoveryKey && <label className="check"><input type="checkbox" checked={lossConfirmed} onChange={event => setLoss(event.target.checked)} />{t('元のキーなしで続けるとアクセスを失う可能性があります。', 'I understand I may lose access if I continue without the original key.')}</label>}
        <button className="primary" disabled={action.busy || !switchConfirmed || (!preview.hasRecoveryKey && !lossConfirmed)} onClick={() => void action.run(apply)}>{t('引き継ぎを確定', 'Confirm recovery')}</button>
        <button disabled={action.busy} onClick={() => setPreview(null)}>{t('入力に戻る', 'Back to key entry')}</button>
      </>}
      {action.busy && <Busy t={t} />}
    </section>
  </>
}

export function IdentityCard({ children, returnTo, profile = false }: { children?: ReactNode; returnTo?: string; profile?: boolean }) {
  const { account, t, language } = useSession()
  return <section className={profile && account?.profile.registered ? 'card identity profile' : 'card identity'}>
    {account?.profile.registered
      ? <>{profile && <Icon name="person" />}<strong>{language === 'ja' ? account.profile.nameJa : account.profile.publicUserId}</strong></>
      : <Link className="button" to="/register" state={{ returnTo: returnTo ?? '/' }}>{t('名前を登録', 'Choose a name')}</Link>}
    {children}
  </section>
}
