import { renderToStaticMarkup } from 'react-dom/server'
import { MemoryRouter } from 'react-router'
import { describe, expect, it } from 'vitest'
import { App } from './App'

describe('T01 SPAの起動経路', () => {
  it('トップを表示する', () => {
    const page = renderToStaticMarkup(
      <MemoryRouter initialEntries={['/']}>
        <App initialLanguage="ja" />
      </MemoryRouter>,
    )

    expect(page).toContain('<h1>ヒット＆ブロー</h1>')
  })

  it('未知の経路からトップへ戻れる', () => {
    const page = renderToStaticMarkup(
      <MemoryRouter initialEntries={['/unknown']}>
        <App initialLanguage="ja" />
      </MemoryRouter>,
    )

    expect(page).toContain('ページが見つかりません')
    expect(page).toMatch(/<a href="\/"[^>]*>トップへ戻る<\/a>/)
  })
})
