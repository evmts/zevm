// Host bindings only: conversions and platform calls that VibeLang does not
// allow in a .vibe file (EK0401, EK4402). No client logic belongs here.
// `module` declarations would do, but the pinned AOT does not lower them.
import { closeSync, fsyncSync, mkdirSync, openSync, readFileSync, readSync, readdirSync, renameSync, statSync, writeFileSync } from "node:fs"
import { STATUS_CODES, createServer, type IncomingMessage } from "node:http"
import { crc32 } from "node:zlib"
import { bls12_381 } from "@noble/curves/bls12-381.js"
import { WebSocketServer } from "ws"
import { ALLOC_BASE64 } from "./alloc_data.ts"
import { MessageChannel, Worker, receiveMessageOnPort } from "node:worker_threads"
import { createHmac, randomBytes, timingSafeEqual } from "node:crypto"

/**
 * `v` is a safe integer, or text the caller has checked to be an integer literal.
 * @throws {never}
 */
export function toBig(v: number | string): bigint { return BigInt(v) }
export function crc32Of(b: Uint8Array): number { return crc32(b) }

export function jsonQuote(s: string): string { return JSON.stringify(s) }
/** Decodes a quoted JSON string; null when an escape is malformed or gives half a surrogate pair. */
export function jsonUnquote(t: string): string | null {
  try { const s = JSON.parse(t) as string; return /\p{Surrogate}/u.test(s) ? null : s } catch { return null }
}
export function parseFixtureFile(path: string): unknown { return JSON.parse(readFileSync(path, "utf8")) }
export function numbersText(o: Record<string, number>): string { return JSON.stringify(o) }

/** @throws {never} */
export function decodeUtf8OrNull(b: Uint8Array): string | null {
  try { return new TextDecoder("utf-8", { fatal: true, ignoreBOM: true }).decode(b) } catch { return null }
}
/** @throws {never} */
export function readTextOrNull(path: string): string | null {
  try { return readFileSync(path, "utf8") } catch { return null }
}
export function readBytesOrNull(path: string): Uint8Array | null {
  try { return new Uint8Array(readFileSync(path)) } catch { return null }
}
/** The RLP genesis accounts of a public network. @throws {never} */
export function allocFile(network: string): Uint8Array | null {
  const text = ALLOC_BASE64[network]
  return text === undefined ? null : new Uint8Array(Buffer.from(text, "base64"))
}
export function isDirectory(path: string): boolean { return statSync(path).isDirectory() }
export function listDirectory(path: string): string[] { return readdirSync(path) }
export function programArguments(): string[] { return process.argv.slice(2) }
export function writeOut(line: string): void { process.stdout.write(line + "\n") }
/** @throws {never} */
export function writeError(line: string): void { process.stderr.write(line + "\n") }
export function exitWith(code: number): never { process.exit(code) }
export function monotonicMs(): number { return performance.now() }
const STARTED = Math.floor(Date.now() / 1000)
export function secondsUp(): number { return Math.max(Math.floor(Date.now() / 1000) - STARTED, 0) }
export function residentBytes(): number { return process.memoryUsage.rss() }
/** @throws {never} */
export function unixSeconds(): bigint { return BigInt(Math.floor(Date.now() / 1000)) }
/** Runs `f`; an unexpected exception becomes a "defect: ..." text. */
export function guarded(f: () => string): string {
  try { return f() } catch (e) { return "defect: " + (e instanceof Error ? e.stack ?? e.message : String(e)) }
}

/**
 * False when `f` throws: a library rejecting malformed input.
 * @throws {never}
 */
export function holds(f: () => boolean): boolean {
  try { return f() } catch { return false }
}

/** @throws {never} */
export function fileExists(path: string): boolean {
  try { return statSync(path).isFile() } catch { return false }
}
/** Writes a new file only its owner can read; false when that fails or it exists. */
export function writePrivateFile(directory: string, path: string, text: string): boolean {
  try { mkdirSync(directory, { recursive: true }); writeFileSync(path, text, { flag: "wx", mode: 0o600 }); return true } catch { return false }
}
/** Replaces `directory/checkpoint` in one step (src/checkpoint.zig). @throws {never} */
export function writeCheckpoint(directory: string, text: string): boolean {
  try {
    mkdirSync(directory, { recursive: true })
    const temporary = directory + "/checkpoint.tmp." + randomBytes(8).toString("hex")
    const file = openSync(temporary, "wx")
    try { writeFileSync(file, text); fsyncSync(file) } finally { closeSync(file) }
    renameSync(temporary, directory + "/checkpoint")
    return true
  } catch { return false }
}
export function randomHex(bytes: number): string { return randomBytes(bytes).toString("hex") }
/** HMAC-SHA256 of ASCII text against an unpadded base64url signature, in constant time. */
export function hmacMatches(text: string, signature: string, key: Uint8Array): boolean {
  const given = Buffer.from(signature, "base64url")
  return given.toString("base64url") === signature && given.length === 32 && timingSafeEqual(given, createHmac("sha256", key).update(text, "latin1").digest())
}
/** An HS256 token with the given payload. */
export function signedToken(payload: string, key: Uint8Array): string {
  const input = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9." + Buffer.from(payload).toString("base64url")
  return input + "." + createHmac("sha256", key).update(input).digest("base64url")
}
/** The next bytes of standard input; null at its end. */
export function readInput(): Uint8Array | null {
  const chunk = new Uint8Array(65536)
  while (true) {
    try { const n = readSync(0, chunk); return n === 0 ? null : chunk.slice(0, n) } catch (e) {
      const code = (e as { code?: string }).code
      if (code === "EOF") return null
      if (code !== "EAGAIN") throw e
      Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 5)
    }
  }
}
export function environmentValue(name: string): string { return process.env[name] ?? "" }
/** The bytes of a file, or the Zig name of the error. */
export function readFileOrFault(path: string, limit: number): Uint8Array | string {
  try { const b = readFileSync(path); return b.length > limit ? "FileTooBig" : new Uint8Array(b) } catch (e) {
    const code = (e as { code?: string }).code
    return code === "ENOENT" ? "FileNotFound" : code === "EACCES" ? "AccessDenied" : code === "EISDIR" ? "IsDir" : code === "ENOTDIR" ? "NotDir" : "Unexpected"
  }
}
/** Text over `limit` UTF-8 bytes is cut before its last 64, at the start of a character. */
export function boundedText(text: string, limit: number): string {
  const b = Buffer.from(text)
  if (b.length <= limit) return text
  let cut = limit - 64
  while (cut > 0 && (b[cut]! & 0xc0) === 0x80) cut--
  return b.toString("utf8", 0, cut) + "\n... [truncated at " + String(limit) + " bytes]"
}

/** Text of unpadded base64url; null when it is not canonical. */
export function base64UrlText(s: string): string | null {
  const b = Buffer.from(s, "base64url")
  return b.toString("base64url") === s ? decodeUtf8OrNull(b) : null
}

/** Ends the process normally on the usual stop signals. */
export function exitOnSignals(): void { for (const s of ["SIGINT", "SIGTERM"]) process.on(s, () => process.exit(0)) }
/** Starts or replaces the one repeating timer; null stops it. */
let timer: ReturnType<typeof setInterval> | null = null
export function repeatEvery(seconds: number | null, f: () => void): void {
  if (timer !== null) clearInterval(timer)
  timer = seconds === null ? null : setInterval(f, seconds * 1000)
}

/** How long a request may pause, and how long its body may take: src/rpc/server.zig. */
const READ_TIMEOUT_MS = 15000
const BODY_DEADLINE_MS = 30000
function refusalHeaders(status: number): Record<string, string> {
  const out: Record<string, string> = { connection: "close", "content-length": "0" }
  if (status === 401) out["www-authenticate"] = "Bearer"
  if (status < 0) out["sec-websocket-version"] = "13"
  return out
}
/** `header` gives every value sent under a lower-case name. */
export interface RequestHead { readonly url: string; readonly method: string; readonly version: string; readonly header: (name: string) => readonly string[] }
/**
 * A check returns 0 to go on, or a status that ends the request and the connection; a negative
 * one also names the WebSocket version. `respond` returns null for 204.
 */
function requestHead(req: IncomingMessage): RequestHead {
  const all = new Map<string, string[]>()
  for (let i = 0; i + 1 < req.rawHeaders.length; i += 2) {
    const name = req.rawHeaders[i]!.toLowerCase(), held = all.get(name)
    if (held === undefined) all.set(name, [req.rawHeaders[i + 1]!])
    else held.push(req.rawHeaders[i + 1]!)
  }
  return { url: req.url ?? "", method: req.method ?? "", version: req.httpVersion, header: (name) => all.get(name) ?? [] }
}
/** One open WebSocket: `receive` answers a text message, `close` forgets the connection. */
export interface SocketSession { receive(text: string): string | null; close(): void }
export interface SocketService { check(h: RequestHead): number; open(send: (text: string) => void, stop: (code: number) => void): SocketSession; flush(): void }
export function serveHttp(host: string, port: number, maxBody: number, check: (h: RequestHead) => number, respond: (body: string) => string | null, sockets: SocketService, ready: () => void): void {
  // A defect in one request is reported and logged; the node keeps serving.
  const safely = (f: () => string | null): string | null => {
    try { return f() } catch (e) {
      writeError("defect: " + (e instanceof Error ? e.stack ?? e.message : String(e)))
      return '{"jsonrpc":"2.0","id":null,"error":{"code":-32603,"message":"Internal error"}}'
    }
  }
  const server = createServer({ requireHostHeader: false }, (req, res) => {
    const refuse = (status: number): void => { res.writeHead(Math.abs(status), refusalHeaders(status)); res.end() }
    const end = (status: number, body: string): void => {
      if (req.httpVersion === "1.0" && /(^|,)\s*keep-alive\s*(,|$)/i.test(req.headers.connection ?? "")) res.setHeader("connection", "keep-alive")
      res.writeHead(status, body === "" ? { "content-length": "0" } : { "content-type": "application/json", "content-length": String(Buffer.byteLength(body)) })
      res.end(body)
    }
    const status = check(requestHead(req))
    if (status !== 0) { refuse(status); return }
    const parts: Buffer[] = []
    let size = 0
    let expired = false
    const expire = (): void => { expired = true; clearTimeout(idle); clearTimeout(total); refuse(408); req.destroy() }
    const total = setTimeout(expire, BODY_DEADLINE_MS)
    let idle = setTimeout(expire, READ_TIMEOUT_MS)
    req.on("close", () => { clearTimeout(idle); clearTimeout(total) })
    req.on("data", (c: Buffer) => {
      clearTimeout(idle)
      if (!expired) idle = setTimeout(expire, READ_TIMEOUT_MS)
      size += c.length
      if (size <= maxBody) parts.push(c)
    })
    req.on("end", () => {
      clearTimeout(idle)
      clearTimeout(total)
      if (expired) return
      if (size > maxBody) { refuse(413); return }
      const out = safely(() => respond(decodeUtf8OrNull(Buffer.concat(parts)) ?? "not UTF-8"))
      end(out === null ? 204 : 200, out ?? "")
      sockets.flush()
    })
  })
  const upgrades = new WebSocketServer({ noServer: true, maxPayload: maxBody, perMessageDeflate: false })
  server.on("upgrade", (req, socket, head) => {
    const status = sockets.check(requestHead(req))
    if (status !== 0) {
      const code = Math.abs(status), headers = refusalHeaders(status)
      let lines = ""
      for (const k of Object.keys(headers)) lines += k + ": " + headers[k] + "\r\n"
      socket.end("HTTP/1.1 " + String(code) + " " + (STATUS_CODES[code] ?? "") + "\r\n" + lines + "\r\n")
      return
    }
    upgrades.handleUpgrade(req, socket, head, (ws) => {
      const s = sockets.open((text) => ws.send(text), (code) => ws.close(code))
      ws.on("message", (data, binary) => {
        if (binary) { ws.close(1003); return }
        const out = safely(() => s.receive(data.toString()))
        if (out !== null) ws.send(out)
        sockets.flush()
      })
      ws.on("close", () => s.close())
      ws.on("error", () => s.close())
    })
  })
  server.keepAliveTimeout = READ_TIMEOUT_MS
  server.listen(port, host, ready)
}

export interface PageAnswer { readonly status: number; readonly type: string; readonly body: string }
/** A listener of read-only pages that closes every connection after its answer. */
export function servePages(host: string, port: number, page: (h: RequestHead) => PageAnswer): void {
  const server = createServer({ requireHostHeader: false, maxHeaderSize: 4096 }, (req, res) => {
    const p = page(requestHead(req))
    res.writeHead(p.status, { "content-type": p.type, "content-length": String(Buffer.byteLength(p.body)), connection: "close" })
    res.end(req.method === "HEAD" ? undefined : p.body)
  })
  server.headersTimeout = 5000
  server.listen(port, host)
}

interface Secp256k1Binding { ecdsaRecover(signature: Uint8Array, recovery: number, digest: Uint8Array, compressed: boolean): Uint8Array }
/**
 * libsecp256k1 through the `secp256k1` package. The addon is named directly so
 * that it is embedded in the executable; null where that binary does not load.
 */
function loadSecp256k1(): Secp256k1Binding | null {
  try {
    const addon = process.platform === "darwin" && process.arch === "arm64"
      ? require("secp256k1/prebuilds/darwin-arm64/secp256k1.node")
      : process.platform === "win32" && process.arch === "x64"
      ? require("secp256k1/prebuilds/win32-x64/secp256k1.node")
      : require("secp256k1/prebuilds/linux-x64/secp256k1.glibc.node")
    return require("secp256k1/lib/index.js")(new addon.Secp256k1())
  } catch { return null }
}
const binding = loadSecp256k1()
export const hasNativeRecovery = binding !== null
/** Uncompressed public key, or null when nothing recovers. */
export function nativeRecover(digest: Uint8Array, signature: Uint8Array, recovery: number): Uint8Array | null {
  try { return binding!.ecdsaRecover(signature, recovery, digest, false) } catch { return null }
}

export type PublicPoint = InstanceType<typeof bls12_381.G1.Point>
/** A compressed BLS public key, or null when it is not a point of the group or is the identity. */
export function blsPointOrNull(key: Uint8Array): PublicPoint | null {
  try {
    const p = bls12_381.G1.Point.fromBytes(key)
    p.assertValidity()
    return p.is0() ? null : p
  } catch { return null }
}

// EVM execution is synchronous, so a forked chain waits for its upstream node: a
// worker makes the request while this thread sleeps on a shared word.
// `direct` requests follow no redirect, stop after `idle` ms of silence and name their failure.
const POST_WORKER = `const { workerData } = require("node:worker_threads"); const word = new Int32Array(workerData.word), port = workerData.port
port.on("message", async (m) => {
  let answer = null
  if (m.direct) {
    const stop = new AbortController(); let why = "NetworkFailed"
    const late = () => { why = "UpstreamTimeout"; stop.abort() }
    const total = setTimeout(late, m.timeout); let idle = setTimeout(late, m.idle)
    try {
      const headers = { "accept-encoding": "identity", ...(m.body === null ? {} : { "content-type": "application/json" }), ...(m.token === null ? {} : { authorization: "Bearer " + m.token }) }
      const r = await fetch(m.url, { method: m.body === null ? "GET" : "POST", headers, body: m.body ?? undefined, redirect: "manual", signal: stop.signal })
      const parts = []; let size = 0
      if (Number(r.headers.get("content-length") ?? 0) > m.limit) { why = "ResponseTooLarge"; throw 0 }
      if (r.body) for await (const c of r.body) { clearTimeout(idle); idle = setTimeout(late, m.idle); size += c.length; if (size > m.limit) { why = "ResponseTooLarge"; throw 0 } parts.push(c) }
      answer = { status: r.status, text: Buffer.concat(parts).toString("utf8"), version: null }
    } catch { answer = { status: 0, text: why, version: null }; stop.abort() }
    clearTimeout(total); clearTimeout(idle)
  } else try {
    const signal = AbortSignal.timeout(m.timeout)
    const r = m.body === null ? await fetch(m.url, { signal }) : await fetch(m.url, { method: "POST", headers: { "content-type": "application/json" }, body: m.body, signal })
    const bytes = Buffer.from(await r.arrayBuffer())
    const version = r.headers.get("eth-consensus-version") ?? r.headers.get("consensus_version")
    answer = bytes.length > m.limit ? { status: 0, text: "", version } : { status: r.status, text: bytes.toString("utf8"), version }
  } catch {}
  port.postMessage({ id: m.id, answer }); Atomics.store(word, 0, m.id); Atomics.notify(word, 0)
})`
let poster: { readonly word: Int32Array, readonly port: MessageChannel["port1"] } | null = null
let postId = 0
/** An HTTP answer; status 0 stands for a body over the limit. */
export interface FetchedText { readonly status: number; readonly text: string; readonly version: string | null }
/** GET, or POST of a JSON body, that blocks until the answer; null for a network failure. @throws {never} */
export function fetchAndWait(url: string, body: string | null, timeout: number, limit: number): FetchedText | null { return exchange({ url, body, timeout, limit }) }
/** A request to an operator's node; status 0 carries the name of the failure. */
export function fetchDirect(url: string, body: string | null, token: string | null, limit: number): FetchedText {
  return exchange({ url, body, token, limit, timeout: 20000, idle: 10000, direct: true }) ?? { status: 0, text: "UpstreamTimeout", version: null }
}
interface Exchange { readonly url: string; readonly body: string | null; readonly timeout: number; readonly limit: number; readonly token?: string | null; readonly idle?: number; readonly direct?: boolean }
/** @throws {never} */
function exchange(request: Exchange): FetchedText | null {
  if (poster === null) {
    const word = new Int32Array(new SharedArrayBuffer(4)), channel = new MessageChannel()
    new Worker(POST_WORKER, { eval: true, workerData: { word: word.buffer, port: channel.port2 }, transferList: [channel.port2] }).unref()
    poster = { word, port: channel.port1 }
  }
  const id = ++postId, until = Date.now() + request.timeout + 1000
  poster.port.postMessage({ ...request, id })
  for (let seen = Atomics.load(poster.word, 0); seen !== id; seen = Atomics.load(poster.word, 0)) {
    if (Date.now() > until) return null
    Atomics.wait(poster.word, 0, seen, 1000)
  }
  // The signal can overtake the message.
  while (Date.now() <= until) {
    const m = receiveMessageOnPort(poster.port)
    if (m === undefined) Atomics.wait(poster.word, 0, id, 1)
    else if (m.message.id === id) return m.message.answer
  }
  return null
}
/** Posts JSON; null for a failure or a status other than 200. @throws {never} */
export function postAndWait(url: string, body: string, timeout: number): string | null {
  const r = fetchAndWait(url, body, timeout, 32 * 1024 * 1024)
  return r !== null && r.status === 200 ? r.text : null
}
