import { renderToStaticMarkup } from 'react-dom/server'
import { describe, expect, it, vi } from 'vitest'
import { latestRequest, recover, selectLanguage, destination, errorMessage } from '../lib/identity'

describe('T10 SPA共通・登録と復元', () => {
  it('VT-15 復元の応答消失時は受付を照会して本人状態を再取得', async () => {
    const call = vi.fn().mockRejectedValueOnce(new Error('network'))
      .mockResolvedValueOnce({ reason: 'ok', restored: true, bindingGeneration: 2 })
      .mockResolvedValueOnce({ reason: 'ok', bindingGeneration: 2 })
    await expect(recover(call, { operationId: 'example', bindingGeneration: 1 })).resolves.toMatchObject({ bindingGeneration: 2 })
    expect(call.mock.calls.map(([name]) => name)).toEqual(['confirm_recovery', 'recovery_status', 'bootstrap'])
  })

  it('VT-16 対戦と観戦の招待を元の目的のまま保持', () => {
    expect(destination('/rooms/AB3X7K/watch')).toBe('/rooms/AB3X7K/watch')
    expect(destination('/rooms/AB3X7K/play')).toBe('/rooms/AB3X7K/play')
    expect(destination('//other.test')).toBe('/')
  })

  it('VT-17 候補取得は最後に要求された選択だけを採用', async () => {
    const load = latestRequest<string>()
    let complete!: (value: string) => void
    const first = load(() => new Promise(resolve => { complete = resolve }))
    const second = load(async () => 'latest')
    complete('previous')
    await expect(first).resolves.toBeUndefined()
    await expect(second).resolves.toBe('latest')
  })

  it('VT-18 保存とブラウザーの優先順および英語フォールバック', () => {
    expect(selectLanguage('en', ['ja-JP'])).toBe('en')
    expect(selectLanguage(null, ['fr', 'ja-JP', 'en-US'])).toBe('ja')
    expect(selectLanguage(null, ['en-US', 'ja-JP'])).toBe('en')
    expect(selectLanguage(null, ['fr'])).toBe('en')
  })

  it('VT-19 理由コードだけから安全なエラーを表示', () => {
    const reasons = ['auth_required', 'full', 'invalid_input', 'not_found', 'expired', 'unavailable', 'network', 'unconfirmed']
    expect(new Set(reasons.map(reason => errorMessage(reason, 'en'))).size).toBe(reasons.length)
    expect(errorMessage('<secret> SQL SET', 'en')).not.toContain('SQL')
  })

  it('VT-27 辞書・翻訳・入力をテキストと入力値にする', () => {
    const value = '<img data-synthetic="example">'
    const markup = renderToStaticMarkup(<><span>{value}</span><input defaultValue={value} /></>)
    expect(markup).not.toContain('<img')
    expect(markup.match(/&lt;img/g)).toHaveLength(2)
  })
})
