import { execFileSync, spawnSync } from 'node:child_process'
import { lstatSync, readdirSync, readFileSync } from 'node:fs'
import { join, resolve } from 'node:path'
import process from 'node:process'
import { fileURLToPath } from 'node:url'

export const publicRepository = 'built-by-nori/hit-and-blow-source'
const publicOwner = publicRepository.split('/')[0]
export const pagesBase = '/hit-and-blow-source/'
export const commitSha = /^[0-9a-f]{40}$/

// Only explicitly authored messages are safe to print in CI logs.
export class ReleaseError extends Error {}

export function safeFailure(error) {
  return error instanceof ReleaseError ? error.message : 'Unexpected input or I/O failure'
}

export const requiredPublicPaths = [
  'index.html', 'src/main.tsx', 'eslint.config.js', 'vite.config.ts', 'tsconfig.json',
  'package.json', 'package-lock.json', 'tests/verify-public.mjs',
  'README.md', '.github/workflows/ci.yml', '.github/workflows/deploy-pages.yml', 'SOURCE_COMMIT',
]

export function validPath(path) {
  return path.split('/').every(part =>
    /^(?!\.{1,2}$)(?!.*\.$)[a-z0-9_.-]+$/i.test(part) && part.toLowerCase() !== '.git')
}

export function publishedPath(path) {
  if (requiredPublicPaths.includes(path)) return true
  if (path.split('/').some(part => /^(?:docs|node_modules|dist|coverage|agents|handoff|readme)(?:\.|$)/i.test(part) ||
    part.startsWith('.'))) return false
  return /^(?:src\/(?:[\w-]+\/)*[\w.-]+\.(?:tsx?|css)|supabase\/migrations\/\d{14}_[\w-]+\.sql|supabase\/tests\/\d{2}_[\w-]+\.test\.sql)$/.test(path)
}

export function git(repo, ...args) {
  try {
    return execFileSync('git', ['-C', repo, ...args], {
      stdio: ['ignore', 'pipe', 'pipe'], maxBuffer: 16 * 1024 * 1024,
    })
  } catch {
    throw new ReleaseError('Git operation failed')
  }
}

const utf8 = new TextDecoder('utf-8', { fatal: true, ignoreBOM: true })

export function entries(repo, sha) {
  if (!commitSha.test(sha)) throw new ReleaseError('Invalid commit SHA')
  const records = utf8.decode(git(repo, 'ls-tree', '-rz', '--full-tree', sha)).split('\0')
  records.pop()
  const paths = new Set()
  return records.map(record => {
    const match = /^(\d{6}) (\w+) ([0-9a-f]{40})\t(.+)$/.exec(record)
    if (!match || !validPath(match[4])) throw new ReleaseError('Invalid Git tree path')
    const [, mode, type, oid, path] = match
    if (paths.has(path.toLowerCase())) throw new ReleaseError('Ambiguous Git tree path')
    paths.add(path.toLowerCase())
    return { mode, type, oid, path }
  })
}

export function readPublicBlob(repo, entry) {
  if (entry.mode !== '100644' || entry.type !== 'blob') throw new ReleaseError('Unexpected public file mode')
  const contents = git(repo, 'cat-file', 'blob', entry.oid)
  const text = inspectText(contents)
  if (entry.path.startsWith('supabase/migrations/') && /https?:\/\/[a-z0-9-]+\.supabase\.co\b/i.test(text)) {
    throw new ReleaseError('Unexpected service reference in a migration')
  }
  return contents
}

const secretPatterns = [
  /-----BEGIN (?:[A-Z0-9 ]+ )?PRIVATE KEY-----/,
  /\b(?:gh[pousr]_[a-z\d]{20,}|github_pat_[a-z\d_]{20,}|sb_secret_[a-z\d_-]{12,})\b/i,
  /\b(?:AKIA|ASIA)[A-Z0-9]{16}\b/,
  /\b(?:postgres(?:ql)?|https?):\/\/[^\s/'"`<>:@]+:[^\s/'"`<>@]+@/i,
]

const secretAssignment = /\b(?:[a-z\d]+_)*(?:service_role_key|turnstile_secret(?:_key)?|(?:database|db)_password|gh_token|public_sync_token)\b['"]?[ \t]*(?:=(?!=|>)|:)[ \t]*/gi
const literalValue = /^(?:"[^"\r\n]|'[^'\r\n]|`[^`\r\n]|[^\s"'`#,;}\]])/
const credentialReference = /^(?:\$\{\{[ \t]*(?:github\.token|secrets\.[a-z_]\w*)[ \t]*\}\}|\$(?:\{[a-z_]\w*\}|[a-z_]\w*))(?=$|[\s,;}\]])/i

function hasSecretAssignment(text) {
  for (const match of text.matchAll(secretAssignment)) {
    const value = text.slice(match.index + match[0].length)
    if (literalValue.test(value) && !credentialReference.test(value)) return true
  }
  return false
}

export function inspectText(contents) {
  const value = utf8.decode(contents)
  if (secretPatterns.some(pattern => pattern.test(value)) || hasSecretAssignment(value) || value.match(/\beyJ[A-Za-z\d_-]+\.[A-Za-z\d_-]+\.[A-Za-z\d_-]+\b/g)?.some(token => {
    // The app distributes a publishable key. Legacy anonymous-role JWTs are public too.
    try {
      return JSON.parse(Buffer.from(token.split('.')[1], 'base64url')).role !== 'anon'
    } catch {
      return true
    }
  })) throw new ReleaseError('Sensitive content detected')
  if (/\0|[#@]\s*sourceMappingURL\s*=/.test(value)) throw new ReleaseError('Unexpected public file content')
  return value
}

export function inspectSource(repo) {
  const sha = git(repo, 'rev-parse', 'HEAD').toString().trim()
  const tree = new Map(entries(repo, sha).map(entry => [entry.path, entry]))
  if (requiredPublicPaths.some(path => !tree.has(path))) throw new ReleaseError('Incomplete public snapshot')
  for (const [path, entry] of tree) {
    if (!publishedPath(path)) throw new ReleaseError('Unexpected public path')
    const contents = readPublicBlob(repo, entry)
    if (path === 'SOURCE_COMMIT' && !/^[0-9a-f]{40}\n$/.test(contents.toString())) {
      throw new ReleaseError('Invalid SOURCE_COMMIT')
    }
  }
}

const assetPath = /^assets\/[\w-]+-[\w-]{8,}\.(?:js|css)$/

export function inspectArtifact(dir) {
  if (!lstatSync(dir).isDirectory()) throw new ReleaseError('Invalid artifact directory')
  const files = new Map()
  function collect(path) {
    for (const name of readdirSync(join(dir, path))) {
      const relative = path ? path + '/' + name : name
      const absolute = join(dir, relative)
      const stat = lstatSync(absolute)
      if (relative === 'assets' && stat.isDirectory()) {
        collect(relative)
      } else {
        if (!stat.isFile() || stat.nlink !== 1 || (relative !== 'index.html' && !assetPath.test(relative))) {
          throw new ReleaseError('Unexpected artifact file')
        }
        files.set(relative, inspectText(readFileSync(absolute)))
      }
    }
  }
  collect('')
  const html = files.get('index.html')
  if (!html || /<\s*base\b/i.test(html)) throw new ReleaseError('Invalid Pages entry')
  const references = [...html.matchAll(/\s(?:src|href)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))/gi)]
    .map(([, doubleQuoted, singleQuoted, unquoted]) => doubleQuoted ?? singleQuoted ?? unquoted)
  const entry = /<script\b[^>]*\ssrc\s*=\s*["'](\/hit-and-blow-source\/assets\/[\w-]+\.js)["']/i.exec(html)?.[1]
  if (!entry || references.some(ref => !ref.startsWith(pagesBase) ||
    !assetPath.test(ref.slice(pagesBase.length)) || !files.has(ref.slice(pagesBase.length)))) {
    throw new ReleaseError('Invalid Pages asset reference')
  }
}

export function deploymentAllowed({ repository, event, ref, actor, triggeringActor, sha, approvedSha, mainSha }, runs) {
  return repository === publicRepository && event === 'workflow_dispatch' && ref === 'refs/heads/main' &&
    actor === publicOwner && triggeringActor === publicOwner &&
    commitSha.test(sha) && sha === approvedSha && sha === mainSha &&
    runs.some(run => run.event === 'push' && run.path === '.github/workflows/ci.yml' &&
      run.head_branch === 'main' && run.head_sha === sha && run.head_repository?.full_name === publicRepository &&
      run.status === 'completed' && run.conclusion === 'success')
}

export function productionBuildEnv(env) {
  const { PATH, VITE_SUPABASE_URL, VITE_SUPABASE_PUBLISHABLE_KEY, VITE_TURNSTILE_SITE_KEY } = env
  if (!/^https:\/\/[a-z0-9-]+\.supabase\.co\/?$/.test(VITE_SUPABASE_URL) ||
    !/^sb_publishable_[a-z0-9_-]{16,}$/i.test(VITE_SUPABASE_PUBLISHABLE_KEY) ||
    !/^0x[a-z0-9_-]{15,}$/i.test(VITE_TURNSTILE_SITE_KEY)) {
    throw new ReleaseError('Invalid public build configuration')
  }
  return { PATH, VITE_SUPABASE_URL, VITE_SUPABASE_PUBLISHABLE_KEY, VITE_TURNSTILE_SITE_KEY }
}

function productionBuild() {
  if (readdirSync('.').some(path => /^\.env(?:\.|$)/.test(path))) {
    throw new ReleaseError('Unexpected dotenv file in production build workspace')
  }
  const result = spawnSync('npm', ['run', 'build'], {
    env: productionBuildEnv(process.env), maxBuffer: 16 * 1024 * 1024,
  })
  for (const output of [result.stdout, result.stderr]) {
    if (output) inspectText(output)
  }
  if (result.status !== 0) throw new ReleaseError('Production build failed')
  inspectArtifact('dist')
}

function checkDeployment(mainSha, ciFile) {
  const event = {
    repository: process.env.GITHUB_REPOSITORY, event: process.env.GITHUB_EVENT_NAME,
    ref: process.env.GITHUB_REF, sha: process.env.GITHUB_SHA, approvedSha: process.env.APPROVED_SHA, mainSha,
    actor: process.env.GITHUB_ACTOR, triggeringActor: process.env.GITHUB_TRIGGERING_ACTOR,
  }
  const { workflow_runs: runs } = JSON.parse(readFileSync(ciFile, 'utf8'))
  if (!deploymentAllowed(event, runs)) throw new ReleaseError('Pages deployment conditions were not met')
}

if (process.argv[1] && fileURLToPath(import.meta.url) === resolve(process.argv[1])) {
  try {
    const [mode, ...args] = process.argv.slice(2)
    if (mode === 'source') inspectSource(args[0] ?? '.')
    else if (mode === 'artifact') inspectArtifact(args[0] ?? 'dist')
    else if (mode === 'production-build') productionBuild()
    else if (mode === 'deployment') checkDeployment(...args)
    else throw new ReleaseError('Unknown public verification command')
    console.log('Public verification passed')
  } catch (error) {
    console.error('Public verification failed: %s', safeFailure(error))
    process.exitCode = 1
  }
}
