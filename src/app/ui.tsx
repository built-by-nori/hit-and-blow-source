import { useEffect, useId, useRef, type ReactNode } from 'react'
import { Link } from 'react-router'
import { useSession } from './session'
import { errorMessage, type Language, type Translate } from '../lib/identity'

export function Notice({ reason, language }: { reason: string; language: Language }) {
  return reason && <p className="notice" role="alert">{errorMessage(reason, language)}</p>
}

export function Busy({ t }: { t: Translate }) {
  return <p role="status">{t('処理中…', 'Working…')}</p>
}

export function ScreenHeader({ children, back, context }: { children: ReactNode; back?: boolean; context?: ReactNode }) {
  const { t, language, changeLanguage } = useSession()
  return <header className="screen-header">
    <div className="screen-heading">
      {back && <Link className="brand back" to="/" aria-label={t('トップへ戻る', 'Return home')}>‹</Link>}
      <div className="screen-title">{children}{context}</div>
    </div>
    <div className="language" role="group" aria-label={t('表示言語', 'Display language')}>
      <button lang="ja" aria-pressed={language === 'ja'} onClick={() => changeLanguage('ja')}>JP</button>
      <button lang="en" aria-pressed={language === 'en'} onClick={() => changeLanguage('en')}>EN</button>
    </div>
  </header>
}

export function PageHeading({ children }: { children: ReactNode }) {
  return <ScreenHeader back><h1>{children}</h1></ScreenHeader>
}

const iconPaths = {
  eye: <><path d="M2 12s3.6-7 10-7 10 7 10 7-3.6 7-10 7-10-7-10-7Z" /><circle cx="12" cy="12" r="3" /></>,
  trophy: <><path d="M7 3h10v7a5 5 0 0 1-10 0V3ZM7 5H3v3a4 4 0 0 0 4 4m10-7h4v3a4 4 0 0 1-4 4m-5 3v6m-4 0h8" /></>,
  person: <><circle cx="12" cy="7" r="4" /><path d="M4 22v-3a8 8 0 0 1 16 0v3" /></>,
  book: <path d="M12 6C10 3 7 3 3 3v16c4 0 7 0 9 2 2-2 5-2 9-2V3c-4 0-7 0-9 3v15" />,
}

export function Icon({ name }: { name: keyof typeof iconPaths }) {
  return <svg className="icon" aria-hidden="true" viewBox="0 0 24 24" fill="none" stroke="currentColor"
    strokeWidth="1.7" strokeLinecap="round" strokeLinejoin="round">{iconPaths[name]}</svg>
}

export function Progress({ label, value, max }: { label: string; value: number; max: number }) {
  return <progress aria-label={label} value={value} max={max} />
}

export function Dialog({ title, children, close, busy = false, t }: {
  title: string; children: ReactNode; close: () => void; busy?: boolean; t: Translate
}) {
  const dialog = useRef<HTMLDialogElement>(null)
  const id = useId()
  useEffect(() => {
    const element = dialog.current
    const previous = document.activeElement as HTMLElement | null
    element?.showModal()
    element?.querySelector<HTMLElement>('[data-dialog-close]')?.focus()
    return () => {
      element?.close()
      if (previous?.isConnected) previous.focus()
    }
  }, [])
  return <dialog ref={dialog} aria-labelledby={id} onCancel={event => {
    event.preventDefault()
    if (!busy) close()
  }}>
    <h2 id={id}>{title}</h2>
    {children}
    <button type="button" data-dialog-close disabled={busy} onClick={close}>{t('閉じる', 'Close')}</button>
  </dialog>
}

export function Confirm({ title, children, close, confirm, busy, disabled, t }: {
  title: string; children?: ReactNode; close: () => void; confirm: () => void; busy?: boolean; disabled?: boolean; t: Translate
}) {
  return <Dialog title={title} close={close} busy={busy} t={t}>
    {children}
    <button type="button" className="primary" disabled={busy || disabled} onClick={confirm}
      onKeyDown={event => { if (event.key === 'Enter') event.preventDefault() }}>{t('確認して続ける', 'Confirm and continue')}</button>
    {busy && <Busy t={t} />}
  </Dialog>
}
