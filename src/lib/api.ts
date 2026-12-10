import type { Database, Json } from './database.types'

export type PublicName = { publicUserId: string; nameJa: string }
export type Profile = Partial<PublicName> & {
  registered: boolean
  bindingGeneration: number
  participationGeneration: number
  hasRecoveryKey: boolean
}
export type Category = 'adjective' | 'animal' | 'role'
export type Word = { category: Category; id: string; word: string; ja: string }
export type Dictionary = {
  version: number
  words: Word[]
  prohibitedPairs: { adjectiveId: string; animalId: string }[]
}
export type Selection = { adjectiveId: string; animalId: string; roleId: string | null }
export type Candidate = PublicName & Selection & { candidateId: string; expiresAt: string }
export type Comparison = { matches: number; rating?: number }
export type RecoveryPreview = {
  challengeId: string
  expiresAt: string
  current: Comparison
  target: Comparison
  hasRecoveryKey: boolean
}

type Functions = Database['api']['Functions']
export type RpcName = Exclude<keyof Functions, 'api_probe'>
export type Payload = { [name: string]: Json | undefined }
export type Result = { reason?: string }
export interface Api {
  rpc<N extends RpcName, T extends object = Result>(name: N, ...args: Functions[N]['Args'] extends Record<PropertyKey, never>
    ? [payload?: undefined, signal?: AbortSignal]
    : [payload: Payload, signal?: AbortSignal]): Promise<T & Result>
  session(): Promise<string | null>
  signIn(captchaToken?: string): Promise<string>
  onSession(callback: (subject: string | null) => void): () => void
  subscribe(topic: string, refresh: () => void, connected: (ready: boolean) => void): () => void
}

export class ApiError extends Error {
  constructor(public readonly reason: string) { super(reason) }
}

export function checked<T extends Result>(response: T): T {
  if (response.reason && response.reason !== 'ok') throw new ApiError(response.reason)
  return response
}

export function reasonOf(error: unknown) {
  return error instanceof ApiError ? error.reason : 'network'
}
