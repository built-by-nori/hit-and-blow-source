export type Language = 'ja' | 'en'
export type Translate = (ja: string, en: string) => string

export function selectLanguage(saved: string | null, preferences: readonly string[]): Language {
  if (saved === 'ja' || saved === 'en') return saved
  for (const preference of preferences) {
    const code = preference.toLowerCase().split('-')[0]
    if (code === 'ja' || code === 'en') return code
  }
  return 'en'
}

const memory = new Map<string, string>()

export function preference(key: string, value?: string): string | null {
  if (value !== undefined) memory.set(key, value)
  try {
    if (value !== undefined) localStorage.setItem('hit-and-blow:' + key, value)
    return memory.get(key) ?? localStorage.getItem('hit-and-blow:' + key)
  } catch {
    return memory.get(key) ?? null
  }
}

export function tabValue(key: string, value?: string | null): string | null {
  try {
    const name = 'hit-and-blow:' + key
    if (value === null) sessionStorage.removeItem(name)
    else if (value !== undefined) sessionStorage.setItem(name, value)
    return sessionStorage.getItem(name)
  } catch {
    return null
  }
}

export function destination(path: string | undefined) {
  if (path && (/^\/(?:rooms|watch|me|random|recover|rankings)$/.test(path) ||
    /^\/rooms\/[A-Z0-9]{6}\/(?:watch|play)$/i.test(path))) return path
  return '/'
}

export function latestRequest<T>() {
  let sequence = 0
  let previous: Promise<T> | undefined
  return async (request: () => Promise<T>): Promise<T | undefined> => {
    const current = ++sequence
    if (previous) await previous.catch(() => undefined)
    if (current !== sequence) return undefined
    try {
      previous = request()
      const value = await previous
      return current === sequence ? value : undefined
    } catch (error) {
      if (current === sequence) throw error
      return undefined
    }
  }
}

const errors: Record<string, [string, string]> = {
  auth_required: ['認証が無効です。再認証するか復元キーで引き継いでください。', 'Session expired. Sign in again or recover your account with a recovery key.'],
  stale_binding: ['使用中のアカウントが変わりました。本人状態を再取得してください。', 'The active account changed. Reload your account state.'],
  registration_required: ['名前を登録してください。', 'Choose and register a name first.'],
  invalid_input: ['入力または確認項目を見直してください。', 'Check the input and required confirmations.'],
  forbidden: ['この操作は利用できません。選択内容や参加状態を確認してください。', 'This action is unavailable. Check your selection or participation.'],
  not_found: ['対象が見つかりません。コードやキーを確認してください。', 'Could not find the requested item. Check the code or key.'],
  expired: ['期限が切れました。新しい候補や案内を取得してください。', 'This has expired. Request a fresh candidate or invitation.'],
  stale_state: ['状態が変わりました。最新の状態を確認してください。', 'The state changed. Check the latest update.'],
  operation_conflict: ['受付情報が一致しません。最新の状態を確認してください。', 'The operation conflicted with a previous request. Check the latest state.'],
  full: ['満員または選択可能な枠がありません。選び直すか時間をおいて再試行してください。', 'No slots are available. Change your selection or try again later.'],
  unavailable: ['サービスを一時利用できません。時間をおいて再試行してください。', 'The service is temporarily unavailable. Try again later.'],
  rate_limited: ['操作の間隔を空けて再試行してください。', 'Wait a moment before trying again.'],
  network: ['通信を確認できません。接続を確認して再試行してください。', 'Connection could not be confirmed. Check your connection and retry.'],
  unconfirmed: ['結果を確認中です。最新の状態を再取得してください。', 'Checking the result. Refresh to try again.'],
}

export function errorMessage(reason: string, language: Language) {
  const pair = Object.hasOwn(errors, reason) ? errors[reason] :
    ['処理を確認できません。再試行するかトップへ戻ってください。', 'Unable to confirm the operation. Try again or return home.']
  return pair[language === 'ja' ? 0 : 1]
}

type RecoveryReply = { reason?: string; restored?: boolean; bindingGeneration?: number }
type Confirmation = { operationId: string; bindingGeneration: number; challengeId?: string; switchConfirmed?: true; lossConfirmed?: boolean }

export async function recover<T extends RecoveryReply>(
  rpc: (name: 'confirm_recovery' | 'recovery_status' | 'bootstrap', data?: Confirmation | { operationId: string }) => Promise<T>,
  confirmation: Confirmation,
  onRestored?: () => void,
) {
  let result: T
  try {
    result = await rpc('confirm_recovery', confirmation)
  } catch {
    result = await rpc('recovery_status', { operationId: confirmation.operationId })
    if (result.reason === 'not_found') return { reason: 'network' }
  }
  if (result.reason !== 'ok' || !result.restored) return result
  onRestored?.()
  return rpc('bootstrap')
}
