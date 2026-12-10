import { describe, expect, it } from 'vitest'
import { appendRankPage, formatWinRate, monthLabel, rankSections, type RankPage, type RankRow } from './rankings'

const row = (rank: number, name = 'Player' + rank): RankRow => ({ rank, publicUserId: name, nameJa: name, score: 1510 - rank, matches: 5 })
const page = (version: number, rows: RankRow[]): RankPage => ({ version: String(version), rows, category: 'official_elo' })

describe('T12 ランキング・本人戦績', () => {
  it('VT-21 同順位と空席を維持し、一覧と表彰台を重複させない', () => {
    const rows = [row(1, 'Apple'), row(1, 'Bear'), row(3), row(4)]
    for (const category of ['official_elo', 'longest_streak', 'monthly_wins'] as const) {
      const ranking = rankSections(category, rows)
      expect(ranking.podium).toEqual([[rows[0], rows[1]], [], [rows[2]]])
      expect(ranking.list).toEqual([rows[3]])
    }
    expect(rankSections('provisional_elo', rows)).toEqual({ podium: [], list: rows })
    expect(rankSections('official_elo', Array.from({length: 101}, (_, index) => row(1, String(index)))).podium[0]).toHaveLength(101)
  })

  it('VT-21 ページ版が変われば旧版と結合せず、重複IDは限度内で除く', () => {
    expect(appendRankPage(page(4, [row(1)]), page(5, [row(2)]))).toBeNull()
    expect(appendRankPage(page(4, [row(1)]), page(4, [row(1), row(2)]))?.rows).toEqual([row(1), row(2)])
    expect(monthLabel('2026-12-01', 'en')).toBe('2026-12 JST')
    expect(monthLabel('2026-12-01', 'ja')).toBe('2026年12月 JST')
  })

  it('VT-22 未対戦と小数第1位表示を維持する', () => {
    expect([null, 0, 33.3, 66.7, 100].map(formatWinRate)).toEqual(['―', '0.0%', '33.3%', '66.7%', '100.0%'])
  })
})
