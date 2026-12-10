import type { Language } from './identity'

export const categories = ['official_elo', 'provisional_elo', 'longest_streak', 'monthly_wins'] as const
export type RankCategory = typeof categories[number]
export type RankRow = { publicUserId: string; nameJa: string; rank: number; score: number; matches?: number }
export type RankCursor = { category: RankCategory; version: string; score: number; publicUserId: string }
export type RankPage = {
  category: RankCategory
  version: string
  month?: string
  rows: RankRow[]
  nextCursor?: RankCursor
}
export type MyRank = { rank: number | null; qualified: boolean; randomMatches: number; official: boolean; month?: string }
export type PersonalStats = {
  matches: number; wins: number; losses: number; draws: number
  winPercentage: number | null
  currentStreak: number; longestStreak: number; bestAttempts: number | null
  monthlyWins: number; month: string
  rating?: number; highestRating?: number; official?: boolean
  officialRank?: number | null; provisionalRank?: number | null
}

export function rankSections(category: RankCategory, rows: RankRow[]) {
  if (category === 'provisional_elo') return { podium: [], list: rows }
  return {
    podium: [1, 2, 3].map(rank => rows.filter(row => row.rank === rank)),
    list: rows.filter(row => row.rank >= 4),
  }
}

export function appendRankPage(current: RankPage, next: RankPage): RankPage | null {
  if (next.category !== current.category || next.version !== current.version) return null
  const ids = new Set(current.rows.map(row => row.publicUserId))
  return { ...next, rows: current.rows.concat(next.rows.filter(row => !ids.has(row.publicUserId))) }
}

export function formatWinRate(value: number | null) {
  return value === null ? '―' : value.toFixed(1) + '%'
}

export function monthLabel(month: string, language: Language) {
  const [year, value] = month.split('-')
  return language === 'ja' ? `${year}年${Number(value)}月 JST` : `${year}-${value} JST`
}
