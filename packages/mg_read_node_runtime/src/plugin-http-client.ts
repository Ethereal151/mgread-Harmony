/**
 * Runtime-owned HTTP client used only by the public `ctx.http.fetch` API.
 *
 * Responsibilities:
 * - follow Node's system/environment proxy by default while allowing HTTP/2
 *   negotiation with transparent HTTP/1.1 fallback;
 * - route plugin HTTP and Runtime source-resource requests directly through
 *   one explicitly configured upstream proxy with the same negotiation;
 * - supply the Runtime-owned reduced desktop Chrome user-agent unless a
 *   source explicitly overrides it;
 * - switch future requests without mutating process environment or global fetch.
 * - bypass the system proxy for literal loopback targets on every dispatch,
 *   including redirects; explicit source proxies keep their configured route.
 *
 * Notes:
 * - the app supplies the upstream HTTP, HTTPS or SOCKS5 URL;
 * - existing requests retain the dispatcher sampled when they started.
 * - Runtime shutdown aborts active and retiring dispatchers, including unread
 *   response bodies; graceful proxy rebinding must not block a cold restart.
 * - undici 7's SOCKS5 agent passes IP literals as TLS SNI; Node 26 rejects
 *   those requests before a TLS handshake, so reject them without opening a
 *   proxy tunnel until upstream supports omitting SNI for IP destinations.
 */
import { isIP } from "node:net";
import { httpDiagnosticOrigin, withHttpFailureContext } from "./plugin-http-diagnostics.js";
import {
  fetch as undiciFetch,
  Agent,
  EnvHttpProxyAgent,
  ProxyAgent,
  Socks5ProxyAgent,
  type Dispatcher,
} from "undici";
import { Agent as HttpAgent, request as httpRequest, type ClientRequest } from "node:http";
import { Agent as HttpsAgent, request as httpsRequest } from "node:https";
import { connect as netConnect } from "node:net";
import type { Duplex } from "node:stream";
import { connect as tlsConnect } from "node:tls";
import { createBrotliDecompress, createGunzip, createInflate } from "node:zlib";

import type {
  PluginRuntimeHttpClient,
  PluginRuntimeHttpProxyMode,
  PluginRuntimeTraceContext,
} from "./plugin-manager-contract.js";

/** Chrome Stable 152.0.7977.64 reduced desktop UA, verified on 2026-08-31. */
export const defaultPluginUserAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/152.0.0.0 Safari/537.36";

// Bun's native fetch ignores Undici's dispatcher. Use our bundled Fetch
// implementation there so source proxies, loopback bypass, cancellation and
// connection diagnostics retain exactly the same transport contract.
const runtimeFetch: typeof fetch = process.versions.bun
  ? undiciFetch as unknown as typeof fetch : fetch;

const http2TlsOptions = Object.freeze({ allowH2: true as const });

type Socks5Http2Options = NonNullable<ConstructorParameters<typeof Socks5ProxyAgent>[1]> & {
  readonly requestTls: {
    readonly ALPNProtocols: readonly ["h2", "http/1.1"];
  };
};
const socks5Http2Options: Socks5Http2Options = Object.freeze({
  requestTls: Object.freeze({ ALPNProtocols: ["h2", "http/1.1"] as const }),
});

export interface PluginHttpEnvironmentProxyOptions {
  readonly httpProxy?: string;
  readonly httpsProxy?: string;
  readonly noProxy?: string;
}

export class ConfigurablePluginHttpClient implements PluginRuntimeHttpClient {
  readonly #directAgent: Dispatcher;
  readonly #systemProxyAgent: Dispatcher;
  readonly #environmentProxy: PluginHttpEnvironmentProxyOptions;
  readonly #shutdown = new AbortController();
  #proxyAgent: Dispatcher | undefined;
  #proxyUrl: string | undefined;
  #proxyNoProxy: string | undefined;
  readonly #retiring = new Map<Dispatcher, Promise<void>>();
  readonly #systemProxySnapshot: Readonly<Record<string, string | undefined>>;

  constructor(
    environmentProxy: PluginHttpEnvironmentProxyOptions = {},
    private readonly runtimeKind: () => string = () => "unknown",
  ) {
    const httpProxy = environmentProxy.httpProxy ?? process.env.http_proxy ?? process.env.HTTP_PROXY;
    const httpsProxy = environmentProxy.httpsProxy ?? process.env.https_proxy ?? process.env.HTTPS_PROXY ?? httpProxy;
    this.#systemProxySnapshot = Object.freeze({
      systemHttpProxy: httpDiagnosticOrigin(httpProxy), systemHttpsProxy: httpDiagnosticOrigin(httpsProxy),
    });
    this.#environmentProxy = environmentProxy;
    this.#directAgent = new Agent(http2TlsOptions);
    this.#systemProxyAgent = new EnvHttpProxyAgent({
      allowH2: true,
      requestTls: http2TlsOptions,
      ...environmentProxy,
    }).compose((dispatch) => (options, handler) => {
      // Undici 7 NO_PROXY matches hostnames, not CIDR ranges or 127.*.
      // Check each dispatched origin, rather than only the initial fetch URL.
      const hostname = options.origin === undefined ? "" : new URL(options.origin).hostname;
      return isLoopbackHostname(hostname)
        ? this.#directAgent.dispatch(options, handler)
        : dispatch(options, handler);
    });
  }

  configure(proxyUrl: string | undefined, noProxy?: string): void {
    if (this.#proxyUrl === proxyUrl && this.#proxyNoProxy === noProxy) return;
    const next = proxyUrl === undefined
      ? undefined
      : proxyUrl.startsWith("socks5:")
        ? new Socks5ProxyAgent(proxyUrl, socks5Http2Options)
        : new ProxyAgent({
            allowH2: true,
            requestTls: http2TlsOptions,
            uri: proxyUrl,
          });
    const previous = this.#proxyAgent;
    this.#proxyAgent = next;
    this.#proxyUrl = proxyUrl;
    this.#proxyNoProxy = noProxy;
    if (previous !== undefined) this.#retire(previous);
  }

  fetch(
    input: string | URL,
    init: RequestInit,
    trace?: PluginRuntimeTraceContext,
    proxyMode?: PluginRuntimeHttpProxyMode,
  ): Promise<Response> {
    const url = new URL(input.toString());
    const explicitProxy = this.#proxyUrl;
    const noProxy = this.#proxyNoProxy;
    const direct = proxyMode === "direct" || (explicitProxy !== undefined && matchesNoProxy(url, noProxy));
    if (!direct && explicitProxy?.startsWith("socks5:") && process.versions.node.startsWith("26.")) {
      const hostname = url?.hostname.replace(/^\[|\]$/g, "");
      if (url?.protocol === "https:" && hostname !== undefined && isIP(hostname) !== 0) {
        return Promise.reject(new TypeError(
          "SOCKS5 HTTPS requests to IP-address hosts are unavailable with the pinned Node 26 transport.",
        ));
      }
    }
    const requestInit = withBrowserFetchMetadata(input, withDefaultUserAgent({ ...init, signal: init.signal == null
      ? this.#shutdown.signal : AbortSignal.any([init.signal, this.#shutdown.signal]) }));
    // HarmonyOS runs the embedded Node host with --jitless because its W^X
    // policy rejects V8's executable JIT range. That build also omits the
    // WebAssembly global, while Undici's llhttp parser requires it. Keep the
    // public fetch contract alive with Node's native HTTP parser on that
    // platform; desktop and Android retain the negotiated Undici path.
    const native = (globalThis as { readonly WebAssembly?: unknown }).WebAssembly === undefined;
    // Resolve every redirect against the original proxy settings. A redirect
    // can cross into or out of NO_PROXY while a new app setting takes effect.
    const proxyFor = (target: URL): string | undefined => {
      if (proxyMode === "direct") return undefined;
      if (explicitProxy === undefined) return fallbackSystemProxy(target, this.#environmentProxy);
      return matchesNoProxy(target, noProxy) ? undefined : explicitProxy;
    };
    const dispatcher = direct ? this.#directAgent : this.#proxyAgent ?? this.#systemProxyAgent;
    const proxiedInit = { ...requestInit, dispatcher } as RequestInit & { readonly dispatcher: Dispatcher };
    return withHttpFailureContext({
      ...(proxyMode !== "direct" && this.#proxyAgent === undefined ? this.#systemProxySnapshot : {}),
      runtimeKind: this.runtimeKind(),
      targetOrigin: httpDiagnosticOrigin(input),
      route: direct ? "source-direct" : this.#proxyAgent === undefined ? "system-default" : "configured-proxy",
      configuredProxy: httpDiagnosticOrigin(this.#proxyUrl),
      requestTraceId: trace?.traceId,
      runtimeHttpStateAtStart: this.#shutdown.signal.aborted ? "closed" : "open",
    }, () => native
      ? fetchWithoutWebAssembly(url, requestInit, proxyFor)
      : runtimeFetch(input, proxiedInit), () => ({
      runtimeHttpStateAtFailure: this.#shutdown.signal.aborted ? "closed" : "open",
    }));
  }

  async close(): Promise<void> {
    // A gracefully closing Agent may already have detached its pools. The
    // shared signal also cancels response bodies held by those retired pools.
    this.#shutdown.abort();
    const current = this.#proxyAgent;
    this.#proxyAgent = undefined;
    this.#proxyUrl = undefined;
    const agents = new Set([this.#directAgent, this.#systemProxyAgent, ...this.#retiring.keys()]);
    if (current !== undefined) agents.add(current);
    await Promise.allSettled([...agents].map((agent) => agent.destroy()));
  }

  #retire(agent: Dispatcher): void {
    let operation: Promise<void>;
    operation = agent.close().catch(() => {}).finally(() => this.#retiring.delete(agent));
    this.#retiring.set(agent, operation);
  }
}

const fallbackMaximumRedirects = 10;

function fetchWithoutWebAssembly(
  url: URL,
  init: RequestInit,
  proxyFor: (target: URL) => string | undefined,
  redirectCount = 0,
): Promise<Response> {
  const proxyUrl = proxyFor(url);
  if (url.protocol !== "http:" && url.protocol !== "https:") {
    return Promise.reject(new TypeError(`Unsupported URL protocol: ${url.protocol}`));
  }
  const method = (init.method ?? "GET").toUpperCase();
  const headers = new Headers(init.headers);
  const body = fallbackRequestBody(init.body);
  if (body !== undefined && !headers.has("content-length")) headers.set("content-length", String(body.byteLength));

  return new Promise<Response>((resolve, reject) => {
    let settled = false;
    let request: ClientRequest | undefined;
    const finish = <T>(callback: (value: T) => void, value: T): void => {
      if (settled) return;
      settled = true;
      init.signal?.removeEventListener("abort", onAbort);
      callback(value);
    };
    const onAbort = (): void => {
      request?.destroy();
      finish(reject, new DOMException("The operation was aborted.", "AbortError"));
    };
    if (init.signal?.aborted) {
      onAbort();
      return;
    }

    const proxy = proxyUrl === undefined ? undefined : parseFallbackProxy(proxyUrl);
    const transport = createFallbackTransport(url, proxy, headers, method);
    request = transport.request((response) => {
      const chunks: Buffer[] = [];
      const contentEncoding = (String(response.headers["content-encoding"] ?? "").split(",", 1)[0] ?? "").trim().toLowerCase();
      const noBody = method === "HEAD" || [204, 205, 304].includes(response.statusCode ?? 0);
      // Pipe errors from a truncated compressed response do not propagate to
      // the decompressor automatically.
      response.once("error", error => finish(reject, error));
      const decoded = noBody ? response : contentEncoding === "gzip"
        ? response.pipe(createGunzip())
        : contentEncoding === "deflate"
          ? response.pipe(createInflate())
          : contentEncoding === "br"
            ? response.pipe(createBrotliDecompress())
            : response;
      decoded.on("data", (chunk: Buffer | string) => chunks.push(Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk)));
      decoded.once("error", (error) => finish(reject, error));
      decoded.once("end", () => {
        const status = response.statusCode ?? 0;
        const location = response.headers.location;
        if (location !== undefined && [301, 302, 303, 307, 308].includes(status) && init.redirect !== "manual") {
          if (init.redirect === "error" || redirectCount >= fallbackMaximumRedirects) {
            finish(reject, new TypeError("The HTTP redirect limit was exceeded."));
            return;
          }
          const next = URL.parse(location, url.href);
          if (next === null || next.username || next.password) {
            finish(reject, new TypeError("Invalid redirect target."));
            return;
          }
          if (url.origin !== next.origin) {
            for (const name of ["authorization", "cookie", "proxy-authorization", "host"]) headers.delete(name);
            headers.set("sec-fetch-site", "cross-site");
          }
          let nextInit: RequestInit = { ...init, headers };
          if (((status === 301 || status === 302) && method === "POST") ||
              (status === 303 && method !== "HEAD" && method !== "GET")) {
            for (const name of ["content-length", "content-type", "content-encoding", "content-language", "content-location"]) {
              headers.delete(name);
            }
            nextInit = { ...nextInit, method: "GET", body: null };
          }
          fetchWithoutWebAssembly(next, nextInit, proxyFor, redirectCount + 1).then(
            (value) => finish(resolve, value),
            (error: unknown) => finish(reject, error),
          );
          return;
        }
        const responseHeaders = new Headers();
        for (const [name, value] of Object.entries(response.headers)) {
          if (value === undefined) continue;
          if (decoded !== response && (name === "content-encoding" || name === "content-length")) continue;
          responseHeaders.set(name, Array.isArray(value) ? value.join(", ") : value);
        }
        try {
          const result = new Response(noBody ? null : Buffer.concat(chunks), { status, headers: responseHeaders });
          Object.defineProperties(result, {
            url: { value: url.href },
            redirected: { value: redirectCount > 0 },
          });
          finish(resolve, result);
        } catch (error) {
          finish(reject, error);
        }
      });
    });
    init.signal?.addEventListener("abort", onAbort, { once: true });
    request.once("error", (error) => finish(reject, error));
    if (body !== undefined) request.write(body);
    request.end();
  });
}

type FallbackProxy = {
  readonly url: URL;
  readonly usernamePassword?: string;
};

type FallbackTransport = {
  readonly request: (callback: (response: import("node:http").IncomingMessage) => void) => ClientRequest;
};

function parseFallbackProxy(proxyUrl: string): FallbackProxy {
  const url = new URL(proxyUrl);
  if (url.protocol !== "http:" && url.protocol !== "https:" && url.protocol !== "socks5:") {
    throw new TypeError(`The no-WebAssembly HTTP fallback does not support proxy protocol ${url.protocol}`);
  }
  const usernamePassword = url.username.length === 0 && url.password.length === 0
    ? undefined
    : `Basic ${Buffer.from(`${decodeURIComponent(url.username)}:${decodeURIComponent(url.password)}`).toString("base64")}`;
  url.username = "";
  url.password = "";
  return usernamePassword === undefined ? { url } : { url, usernamePassword };
}

function fallbackSystemProxy(url: URL, environment: PluginHttpEnvironmentProxyOptions): string | undefined {
  if (isLoopbackHostname(url.hostname) || matchesNoProxy(url, environment.noProxy)) return undefined;
  return url.protocol === "https:"
    ? environment.httpsProxy ?? environment.httpProxy
    : environment.httpProxy;
}

function matchesNoProxy(url: URL, noProxy: string | undefined): boolean {
  if (noProxy === undefined) return false;
  const host = url.hostname.toLowerCase().replace(/^\[|\]$/g, "");
  const port = url.port || (url.protocol === "https:" ? "443" : "80");
  return noProxy.split(/[;,\s]+/u).some((rawEntry) => {
    let entry = rawEntry.trim().toLowerCase();
    if (entry.length === 0) return false;
    if (entry === "*") return true;
    if (entry.includes("://")) {
      try {
        entry = new URL(entry).host.toLowerCase();
      } catch (_) {
        return false;
      }
    }
    let entryHost = entry;
    let entryPort: string | undefined;
    if (entry.startsWith("[") && entry.includes("]")) {
      const closing = entry.indexOf("]");
      entryHost = entry.slice(1, closing);
      if (entry.charAt(closing + 1) === ":") entryPort = entry.slice(closing + 2);
    } else {
      const separator = entry.lastIndexOf(":");
      if (separator > 0 && entry.indexOf(":") === separator) {
        entryHost = entry.slice(0, separator);
        entryPort = entry.slice(separator + 1);
      }
    }
    if (entryHost.startsWith(".")) entryHost = entryHost.slice(1);
    if (entryPort !== undefined && entryPort !== port) return false;
    return host === entryHost || host.endsWith(`.${entryHost}`);
  });
}

function createFallbackTransport(url: URL, proxy: FallbackProxy | undefined, headers: Headers, method: string): FallbackTransport {
  const targetHeaders = Object.fromEntries(headers.entries());
  if (proxy === undefined) {
    return {
      request: (callback) => (url.protocol === "https:" ? httpsRequest : httpRequest)({
        protocol: url.protocol,
        hostname: url.hostname.replace(/^\[|\]$/g, ""),
        ...(url.port.length === 0 ? {} : { port: Number(url.port) }),
        path: `${url.pathname || "/"}${url.search}`,
        method,
        headers: targetHeaders,
      }, callback),
    };
  }
  if (proxy.url.protocol === "socks5:") {
    const agent = url.protocol === "https:"
      ? new Socks5FallbackAgent(proxy.url)
      : new Socks5HttpFallbackAgent(proxy.url);
    return {
      request: (callback) => (url.protocol === "https:" ? httpsRequest : httpRequest)({
        protocol: url.protocol,
        hostname: url.hostname.replace(/^\[|\]$/g, ""),
        ...(url.port.length === 0 ? {} : { port: Number(url.port) }),
        path: `${url.pathname || "/"}${url.search}`,
        method,
        headers: targetHeaders,
        agent,
      }, callback),
    };
  }
  if (url.protocol === "http:") {
    const proxyHeaders = { ...targetHeaders };
    if (proxyHeaders.host === undefined) proxyHeaders.host = url.host;
    if (proxy.usernamePassword !== undefined) proxyHeaders["proxy-authorization"] = proxy.usernamePassword;
    return {
      request: (callback) => (proxy.url.protocol === "https:" ? httpsRequest : httpRequest)({
        protocol: proxy.url.protocol,
        hostname: proxy.url.hostname,
        ...(proxy.url.port.length === 0 ? {} : { port: Number(proxy.url.port) }),
        path: url.toString(),
        method,
        headers: proxyHeaders,
      }, callback),
    };
  }
  const agent = new HttpConnectFallbackAgent(proxy.url, proxy.usernamePassword);
  return {
    request: (callback) => httpsRequest({
      protocol: url.protocol,
      hostname: url.hostname.replace(/^\[|\]$/g, ""),
      ...(url.port.length === 0 ? {} : { port: Number(url.port) }),
      path: `${url.pathname || "/"}${url.search}`,
      method,
      headers: targetHeaders,
      agent,
    }, callback),
  };
}

class HttpConnectFallbackAgent extends HttpsAgent {
  constructor(private readonly proxy: URL, private readonly proxyAuthorization?: string) {
    super({ keepAlive: false });
  }

  override createConnection(options: { host?: string; hostname?: string; port?: number | string }, callback: (error: Error | null, socket?: Duplex) => void): Duplex | undefined {
    const targetHost = options.hostname ?? options.host ?? "";
    const targetPort = Number(options.port ?? 443);
    const connectRequest = (this.proxy.protocol === "https:" ? httpsRequest : httpRequest)({
      protocol: this.proxy.protocol,
      hostname: this.proxy.hostname,
      ...(this.proxy.port.length === 0 ? {} : { port: Number(this.proxy.port) }),
      method: "CONNECT",
      path: `${targetHost}:${targetPort}`,
      headers: {
        host: `${targetHost}:${targetPort}`,
        ...(this.proxyAuthorization === undefined ? {} : { "proxy-authorization": this.proxyAuthorization }),
      },
    });
    const fail = (error: Error): void => callback(error);
    connectRequest.once("error", fail);
    connectRequest.once("connect", (response, socket) => {
      if (response.statusCode !== 200) {
        socket.destroy();
        fail(new Error(`HTTP proxy CONNECT failed with status ${response.statusCode ?? 0}`));
        return;
      }
      const secureSocket = tlsConnect({ socket, servername: targetHost });
      secureSocket.once("error", fail);
      secureSocket.once("secureConnect", () => callback(null, secureSocket));
    });
    connectRequest.end();
    return undefined;
  }
}

class Socks5FallbackAgent extends HttpsAgent {
  constructor(private readonly proxy: URL) {
    super({ keepAlive: false });
  }

  override createConnection(options: { host?: string; hostname?: string; port?: number | string }, callback: (error: Error | null, socket?: Duplex) => void): Duplex | undefined {
    return createSocks5Connection(this.proxy, options, callback, true);
  }
}

class Socks5HttpFallbackAgent extends HttpAgent {
  constructor(private readonly proxy: URL) {
    super({ keepAlive: false });
  }

  override createConnection(options: { host?: string; hostname?: string; port?: number | string }, callback: (error: Error | null, socket?: Duplex) => void): Duplex | undefined {
    return createSocks5Connection(this.proxy, options, callback, false);
  }
}

function createSocks5Connection(
  proxy: URL,
  options: { host?: string; hostname?: string; port?: number | string },
  callback: (error: Error | null, socket?: Duplex) => void,
  secure: boolean,
): Duplex | undefined {
    const targetHost = options.hostname ?? options.host ?? "";
    const targetPort = Number(options.port ?? 80);
    const socket = netConnect({ host: proxy.hostname, port: Number(proxy.port || 1080) });
    const fail = (error: Error): void => {
      socket.destroy();
      callback(error);
    };
    socket.once("error", fail);
    socket.once("connect", () => {
      socket.write(Buffer.from([5, 1, 0]));
      let buffer = Buffer.alloc(0);
      const onGreeting = (chunk: Buffer): void => {
        buffer = Buffer.concat([buffer, chunk]);
        if (buffer.length < 2) return;
        if (buffer[0] !== 5 || buffer[1] !== 0) {
          fail(new Error("SOCKS5 proxy requires unauthenticated access"));
          return;
        }
        socket.off("data", onGreeting);
        const host = Buffer.from(targetHost);
        socket.write(Buffer.concat([
          Buffer.from([5, 1, 0, 3, host.length]),
          host,
          Buffer.from([(targetPort >> 8) & 0xff, targetPort & 0xff]),
        ]));
        buffer = Buffer.alloc(0);
        socket.on("data", onConnect);
      };
      const onConnect = (chunk: Buffer): void => {
        buffer = Buffer.concat([buffer, chunk]);
        if (buffer.length < 5) return;
        const addressType = buffer[3] ?? 0;
        const addressLength = addressType === 1 ? 4 : addressType === 4 ? 16 : 1 + (buffer[4] ?? 0);
        const packetLength = 4 + addressLength + 2;
        if (buffer.length < packetLength) return;
        socket.off("data", onConnect);
        if (buffer[0] !== 5 || buffer[1] !== 0) {
          fail(new Error(`SOCKS5 proxy CONNECT failed with status ${buffer[1] ?? 0}`));
          return;
        }
        if (!secure) {
          callback(null, socket);
          return;
        }
        const secureSocket = tlsConnect({ socket, servername: targetHost });
        secureSocket.once("error", fail);
        secureSocket.once("secureConnect", () => callback(null, secureSocket));
      };
      socket.on("data", onGreeting);
    });
    return undefined;
}


function fallbackRequestBody(body: unknown): Uint8Array | undefined {
  if (body === undefined || body === null) return undefined;
  if (typeof body === "string") return Buffer.from(body);
  if (body instanceof Uint8Array) return body;
  if (body instanceof ArrayBuffer) return new Uint8Array(body);
  if (ArrayBuffer.isView(body)) return new Uint8Array(body.buffer, body.byteOffset, body.byteLength);
  if (body instanceof URLSearchParams) return Buffer.from(body.toString());
  throw new TypeError("The no-WebAssembly HTTP fallback only supports byte and text request bodies.");
}

function withDefaultUserAgent(init: RequestInit): RequestInit {
  const headers = new Headers(init.headers);
  if (!headers.has("user-agent")) headers.set("user-agent", defaultPluginUserAgent);
  return { ...init, headers };
}

/**
 * `ctx.http.fetch` is the source-facing Fetch API, but on HarmonyOS it is
 * emitted by Node's native HTTP parser instead of ArkWeb. Baozimh's gatekeeper
 * uses the Fetch metadata headers to select its JSON challenge response; a
 * request without them is deliberately served an HTML challenge document.
 * Keep the metadata at this shared HTTP boundary so every source request has
 * the same Fetch contract on both the Undici and no-WebAssembly transports.
 */
function withBrowserFetchMetadata(input: string | URL, init: RequestInit): RequestInit {
  const headers = new Headers(init.headers);
  if (!headers.has("sec-fetch-mode")) headers.set("sec-fetch-mode", "cors");
  if (!headers.has("sec-fetch-dest")) headers.set("sec-fetch-dest", "empty");
  if (!headers.has("sec-fetch-site")) {
    const target = new URL(input.toString());
    const referer = headers.get("referer");
    let site = "none";
    if (referer !== null) {
      try {
        site = new URL(referer).origin === target.origin ? "same-origin" : "cross-site";
      } catch {
        site = "cross-site";
      }
    }
    headers.set("sec-fetch-site", site);
  }
  return { ...init, headers };
}

function isLoopbackHostname(hostname: string): boolean {
  return hostname === "localhost" || hostname === "[::1]" ||
    (isIP(hostname) === 4 && hostname.startsWith("127."));
}
