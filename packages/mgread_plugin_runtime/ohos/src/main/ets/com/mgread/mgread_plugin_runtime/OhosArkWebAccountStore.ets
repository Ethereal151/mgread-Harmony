import fs from '@ohos.file.fs'
import webview from '@ohos.web.webview'

const ACCOUNT_ID_PATTERN = /^mgaccount_[a-f0-9]{32}$/
const PROFILE_DIRECTORY_NAME = 'mgread-account-profiles'
const SNAPSHOT_VERSION = 1
const MAX_COOKIE_COUNT = 256
const MAX_COOKIE_FIELD_LENGTH = 4096

export interface StoredAccountCookie {
  name: string
  value: string
  domain: string
  path: string
  isHttpOnly: boolean
  isSecure: boolean
  samesitePolicy: number
  expiresDate: string
  isSessionCookie: boolean
}

interface StoredAccountSnapshot {
  version: number
  cookies: Array<StoredAccountCookie>
}

export function isAccountPluginId(pluginId: string): boolean {
  return pluginId.startsWith('mgaccount_')
}

export function isValidAccountId(pluginId: string): boolean {
  return ACCOUNT_ID_PATTERN.test(pluginId)
}

/**
 * Provides isolated, persistent per-account cookie storage on HarmonyOS ArkWeb.
 *
 * HarmonyOS ArkWeb exposes only two global cookie/storage scopes: normal
 * (incognito=false) and incognito (incognito=true). Account pages always mount
 * with incognitoMode=true so they never touch the normal plugin cookie jar.
 * Only one account is active in the incognito scope at a time; switching saves
 * the outgoing account's cookies (persistent cookies atomically to private app
 * storage, session cookies in memory only), clears the incognito scope, and
 * restores the incoming account's cookies via configCookieSync(..., true, true).
 *
 * Cookie values and account IDs are never logged.
 */
export default class OhosArkWebAccountStore {
  private storageRoot = ''
  private activeAccountId = ''
  private readonly sessionCookies = new Map<string, Array<StoredAccountCookie>>()
  private switchTail: Promise<void> = Promise.resolve()

  setStorageDirectory(filesDir: string): void {
    if (filesDir.length === 0) return
    this.storageRoot = `${filesDir}/${PROFILE_DIRECTORY_NAME}`
  }

  isConfigured(): boolean {
    return this.storageRoot.length > 0
  }

  getActiveAccountId(): string {
    return this.activeAccountId
  }

  /** Serializes all account-scope switches, saves and clears. */
  runExclusive<T>(work: () => Promise<T>): Promise<T> {
    const previous = this.switchTail
    let release = (): void => {}
    this.switchTail = new Promise<void>((resolve): void => {
      release = resolve
    })
    return previous
      .then(work)
      .finally((): void => {
        release()
      })
  }

  /**
   * Activates `accountId` inside the global incognito ArkWeb scope.
   *
   * Returns `false` if another account is currently active and cannot be
   * evicted (for example, while its visible login dialog is open).
   */
  async activate(accountId: string, canEvictActive: boolean): Promise<boolean> {
    if (!isValidAccountId(accountId) || !this.isConfigured()) return false
    if (this.activeAccountId === accountId) return true
    if (this.activeAccountId.length > 0) {
      if (!canEvictActive) return false
      await this.persistActiveLocked()
    }
    this.clearIncognitoScope()
    const restored = this.loadAccountCookies(accountId)
    for (let i = 0; i < restored.length; i++) {
      this.applyCookie(restored[i])
    }
    this.activeAccountId = accountId
    return true
  }

  /** Persists the active incognito cookie jar when it belongs to `accountId`. */
  async persist(accountId: string): Promise<void> {
    if (!isValidAccountId(accountId) || !this.isConfigured()) return
    if (this.activeAccountId !== accountId) return
    await this.persistActiveLocked()
  }

  /**
   * Clears both persisted and in-memory state for a revoked account.
   * Never clears the normal (non-incognito) WebView cookie or storage scope.
   */
  clear(accountId: string): void {
    if (!isValidAccountId(accountId)) return
    this.sessionCookies.delete(accountId)
    if (this.activeAccountId === accountId) {
      this.clearIncognitoScope()
      this.activeAccountId = ''
    }
    if (!this.isConfigured()) return
    this.deleteFileIfExists(this.snapshotPath(accountId))
    this.deleteFileIfExists(`${this.snapshotPath(accountId)}.tmp`)
  }

  private async persistActiveLocked(): Promise<void> {
    const accountId = this.activeAccountId
    if (!isValidAccountId(accountId) || !this.isConfigured()) return
    const allCookies = await webview.WebCookieManager.fetchAllCookies(true)
    const nowMs = Date.now()
    const persistent = new Array<StoredAccountCookie>()
    const volatile = new Array<StoredAccountCookie>()
    const limit = Math.min(allCookies.length, MAX_COOKIE_COUNT)
    for (let i = 0; i < limit; i++) {
      const normalized = this.normalizeCookie(allCookies[i], nowMs)
      if (normalized === null) continue
      if (normalized.isSessionCookie) {
        volatile.push(normalized)
      } else {
        persistent.push(normalized)
      }
    }
    if (volatile.length > 0) {
      this.sessionCookies.set(accountId, volatile)
    } else {
      this.sessionCookies.delete(accountId)
    }
    this.writeSnapshot(accountId, persistent)
  }

  private clearIncognitoScope(): void {
    try {
      webview.WebCookieManager.clearAllCookiesSync(true)
    } catch (_) {
      // Incognito cookies are volatile; keep clearing storage next.
    }
    try {
      webview.WebStorage.deleteAllData(true)
    } catch (_) {
      // Some WebSQL/storage backends may be uninitialized before first load.
    }
  }

  private normalizeCookie(raw: webview.WebHttpCookie, nowMs: number): StoredAccountCookie | null {
    const name = raw.name
    const value = raw.value
    const domain = raw.domain
    const path = raw.path.length > 0 ? raw.path : '/'
    if (name.length === 0 || domain.length === 0) return null
    if (name.length > MAX_COOKIE_FIELD_LENGTH || value.length > MAX_COOKIE_FIELD_LENGTH) return null
    if (domain.length > 256 || path.length > 1024) return null
    const expiresDate = raw.expiresDate
    if (!raw.isSessionCookie && expiresDate.length > 0) {
      const expiresMs = Date.parse(expiresDate)
      if (Number.isFinite(expiresMs) && expiresMs <= nowMs) return null
    }
    return {
      name: name,
      value: value,
      domain: domain,
      path: path,
      isHttpOnly: raw.isHttpOnly,
      isSecure: raw.isSecure,
      samesitePolicy: raw.samesitePolicy as number,
      expiresDate: expiresDate,
      isSessionCookie: raw.isSessionCookie,
    }
  }

  private loadAccountCookies(accountId: string): Array<StoredAccountCookie> {
    const nowMs = Date.now()
    const result = new Array<StoredAccountCookie>()
    const persisted = this.readSnapshot(accountId)
    for (let i = 0; i < persisted.length; i++) {
      if (!this.isExpired(persisted[i], nowMs)) result.push(persisted[i])
    }
    const volatile = this.sessionCookies.get(accountId)
    if (volatile !== undefined) {
      for (let i = 0; i < volatile.length; i++) {
        if (!this.isExpired(volatile[i], nowMs)) result.push(volatile[i])
      }
    }
    return result
  }

  private isExpired(cookie: StoredAccountCookie, nowMs: number): boolean {
    if (cookie.isSessionCookie || cookie.expiresDate.length === 0) return false
    const expiresMs = Date.parse(cookie.expiresDate)
    return Number.isFinite(expiresMs) && expiresMs <= nowMs
  }

  private applyCookie(cookie: StoredAccountCookie): void {
    const cleanHost = cookie.domain.startsWith('.') ? cookie.domain.substring(1) : cookie.domain
    if (cleanHost.length === 0) return
    const normalizedPath = cookie.path.startsWith('/') ? cookie.path : `/${cookie.path}`
    const url = `https://${cleanHost}${normalizedPath}`
    const parts = new Array<string>()
    parts.push(`${cookie.name}=${cookie.value}`)
    if (cookie.domain.startsWith('.')) {
      parts.push(`Domain=${cookie.domain}`)
    }
    parts.push(`Path=${normalizedPath}`)
    if (!cookie.isSessionCookie && cookie.expiresDate.length > 0) {
      parts.push(`Expires=${cookie.expiresDate}`)
    }
    if (cookie.isHttpOnly) {
      parts.push('HttpOnly')
    }
    if (cookie.isSecure || cookie.samesitePolicy === (webview.WebHttpCookieSameSitePolicy.NONE as number)) {
      parts.push('Secure')
    }
    const sameSite = this.sameSiteHeader(cookie.samesitePolicy)
    if (sameSite.length > 0) {
      parts.push(`SameSite=${sameSite}`)
    }
    try {
      webview.WebCookieManager.configCookieSync(url, parts.join('; '), true, true)
    } catch (_) {
      // Skip an individual malformed cookie rather than breaking the entire restore.
    }
  }

  private sameSiteHeader(policy: number): string {
    if (policy === (webview.WebHttpCookieSameSitePolicy.NONE as number)) return 'None'
    if (policy === (webview.WebHttpCookieSameSitePolicy.LAX as number)) return 'Lax'
    if (policy === (webview.WebHttpCookieSameSitePolicy.STRICT as number)) return 'Strict'
    return ''
  }

  private snapshotPath(accountId: string): string {
    return `${this.storageRoot}/${accountId}.json`
  }

  private ensureDirectory(): void {
    try {
      if (!fs.accessSync(this.storageRoot)) {
        fs.mkdirSync(this.storageRoot, true)
      }
    } catch (_) {
      try {
        fs.mkdirSync(this.storageRoot, true)
      } catch (error) {
        throw error instanceof Error ? error : new Error(String(error))
      }
    }
  }

  private readSnapshot(accountId: string): Array<StoredAccountCookie> {
    const filePath = this.snapshotPath(accountId)
    try {
      if (!fs.accessSync(filePath)) return new Array<StoredAccountCookie>()
      const raw = fs.readTextSync(filePath)
      const parsed = JSON.parse(raw) as StoredAccountSnapshot
      if (parsed.version !== SNAPSHOT_VERSION || !Array.isArray(parsed.cookies)) {
        return new Array<StoredAccountCookie>()
      }
      const valid = new Array<StoredAccountCookie>()
      const limit = Math.min(parsed.cookies.length, MAX_COOKIE_COUNT)
      for (let i = 0; i < limit; i++) {
        const item = parsed.cookies[i]
        if (
          typeof item.name === 'string' &&
          typeof item.value === 'string' &&
          typeof item.domain === 'string' &&
          typeof item.path === 'string' &&
          typeof item.isHttpOnly === 'boolean' &&
          typeof item.isSecure === 'boolean' &&
          typeof item.samesitePolicy === 'number' &&
          typeof item.expiresDate === 'string' &&
          typeof item.isSessionCookie === 'boolean'
        ) {
          valid.push(item)
        }
      }
      return valid
    } catch (_) {
      return new Array<StoredAccountCookie>()
    }
  }

  private writeSnapshot(accountId: string, cookies: Array<StoredAccountCookie>): void {
    const filePath = this.snapshotPath(accountId)
    if (cookies.length === 0) {
      this.deleteFileIfExists(filePath)
      return
    }
    this.ensureDirectory()
    const tempPath = `${filePath}.tmp`
    const payload: StoredAccountSnapshot = {
      version: SNAPSHOT_VERSION,
      cookies: cookies,
    }
    const encoded = JSON.stringify(payload)
    let file: fs.File | null = null
    try {
      file = fs.openSync(tempPath, fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.WRITE_ONLY)
      fs.writeSync(file.fd, encoded)
    } catch (error) {
      this.deleteFileIfExists(tempPath)
      throw error instanceof Error ? error : new Error(String(error))
    } finally {
      if (file !== null) {
        try {
          fs.closeSync(file)
        } catch (_) {
          // Best-effort descriptor release.
        }
      }
    }
    try {
      fs.renameSync(tempPath, filePath)
    } catch (error) {
      this.deleteFileIfExists(tempPath)
      throw error instanceof Error ? error : new Error(String(error))
    }
  }

  private deleteFileIfExists(filePath: string): void {
    try {
      if (fs.accessSync(filePath)) fs.unlinkSync(filePath)
    } catch (_) {
      // Missing or already-removed snapshot is expected after logout.
    }
  }
}
