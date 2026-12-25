// CowChain: a ZEVM chain that can branch. Each branch is a live, independent
// chain in its own process, sharing unmodified memory with its parent.
import { randomBytes } from 'node:crypto'
import { spawn } from 'node:child_process'
import { createRequire } from 'node:module'
import net from 'node:net'
import { resolve as resolvePath } from 'node:path'

const FRAME_HEADER = 5
const MAX_FRAME = 256 * 2 ** 20 // MAX_FRAME in host/cow_host.c
const CONNECT_TIMEOUT_MS = 10_000

export class BranchError extends Error {
  /** @param {'DEADLINE' | 'GONE' | 'REFUSED' | 'START'} code */
  constructor(code, message) {
    super(message)
    this.name = 'BranchError'
    this.code = code
  }
}

function frame(type, ...parts) {
  const body = Buffer.concat(parts)
  if (body.length > MAX_FRAME) throw new RangeError('request exceeds 256 MiB')
  const head = Buffer.alloc(FRAME_HEADER)
  head.writeUInt32LE(body.length, 0)
  head.write(type, 4, 'latin1')
  return Buffer.concat([head, body])
}
function u32(n) {
  const b = Buffer.alloc(4)
  b.writeUInt32LE(n)
  return b
}

/** Splits a socket into frames and hands each to `onFrame(type, payload)`. */
function readFrames(socket, onFrame) {
  let chunks = []
  let size = 0
  let need = FRAME_HEADER
  socket.on('data', (chunk) => {
    chunks.push(chunk)
    size += chunk.length
    if (size < need) return
    let all = chunks.length === 1 ? chunk : Buffer.concat(chunks)
    for (;;) {
      need = all.length < FRAME_HEADER ? FRAME_HEADER : FRAME_HEADER + all.readUInt32LE(0)
      if (all.length < need) break
      onFrame(String.fromCharCode(all[4]), all.subarray(FRAME_HEADER, need))
      all = all.subarray(need)
    }
    chunks = [all]
    size = all.length
  })
}

/** Accepts host connections and matches each to the branch that expects it. */
class Hub {
  #expected = new Map()
  #server
  #open = 0
  name = `zevm-cow-${process.pid}-${randomBytes(16).toString('hex')}`

  async listen() {
    this.#server = net.createServer((socket) => this.#accept(socket))
    await new Promise((resolve, reject) => {
      this.#server.once('error', reject)
      // A leading NUL selects Linux's abstract namespace: no file to leak.
      this.#server.listen(`\0${this.name}`, resolve)
    })
    this.#server.unref()
  }

  expect() {
    const token = randomBytes(16).toString('hex')
    let settle
    const chain = new Promise((resolve, reject) => {
      const timer = setTimeout(() => settle.reject(new BranchError('START', 'chain process did not connect')), CONNECT_TIMEOUT_MS)
      const done = (fn) => (value) => {
        clearTimeout(timer)
        this.#expected.delete(token)
        fn(value)
      }
      settle = { resolve: done(resolve), reject: done(reject) }
    })
    chain.catch(() => {}) // callers that fail earlier never await this
    this.#expected.set(token, settle)
    return { token, chain, cancel: (err) => settle.reject(err) }
  }

  #accept(socket) {
    let chain
    socket.on('error', () => {})
    readFrames(socket, (type, payload) => {
      if (chain) return chain._onFrame(type, payload)
      const token = payload.subarray(4).toString('latin1')
      const waiting = type === 'H' ? this.#expected.get(token) : undefined
      if (!waiting) return socket.destroy() // not one of our processes
      this.#open++
      chain = new CowChain(this, socket, payload.readUInt32LE(0))
      waiting.resolve(chain)
    })
    socket.on('close', () => {
      if (!chain) return
      chain._onClose()
      // Branches outlive the root, so stop listening only after the last one.
      if (--this.#open === 0) this.close()
    })
  }

  close() {
    this.#server.close()
  }
}

export class CowChain {
  #hub
  #socket
  #pending = []
  #gone

  /** Internal: use CowChain.create() or branch(). */
  constructor(hub, socket, pid) {
    this.#hub = hub
    this.#socket = socket
    this.pid = pid
    socket.unref() // an idle chain does not keep the client running
  }

  /**
   * @param {object} options
   * @param {string} options.hostPath built zevm-cow-host
   * @param {string} [options.addonPath] defaults to the installed @evmts/zevm-linux-x64-gnu
   * @param {object} [options.config] zevm_node_create config with snake_case keys, such as { chain_id }
   */
  static async create({ hostPath, addonPath, config = {} }) {
    if (process.platform !== 'linux') throw new BranchError('START', 'CowChain needs Linux')
    if (config.datadir !== undefined) {
      throw new BranchError('START', 'datadir is unsupported: branches would write the same files')
    }
    addonPath ??= createRequire(import.meta.url).resolve('@evmts/zevm-linux-x64-gnu')
    const hub = new Hub()
    await hub.listen()
    const { token, chain, cancel } = hub.expect()
    const child = spawn(resolvePath(hostPath), [resolvePath(addonPath), JSON.stringify(config)], {
      stdio: ['ignore', 'ignore', 'pipe'],
      env: { ...process.env, ZEVM_COW_SOCKET: hub.name, ZEVM_COW_TOKEN: token },
    })
    let stderr = ''
    child.stderr.on('data', (d) => { stderr = (stderr + d).slice(-4096) })
    child.stderr.unref()
    child.unref()
    child.once('error', (err) => cancel(new BranchError('START', err.message)))
    child.once('close', (code, signal) => cancel(new BranchError('START', stderr.trim() || `host exited: ${signal ?? code}`)))
    try {
      return await chain
    } catch (err) {
      hub.close()
      child.kill('SIGKILL')
      throw err
    }
  }

  /**
   * Send one raw JSON-RPC text; resolves to the response text, or null for a
   * notification. `timeoutMs` is hard: the chain process exits when it
   * passes, even inside a running EVM loop, so set it on branches.
   */
  async rpc(request, { timeoutMs = 0 } = {}) {
    if (!Number.isInteger(timeoutMs) || timeoutMs < 0 || timeoutMs > 0xffffffff) {
      throw new RangeError('timeoutMs must be an integer >= 0')
    }
    return this.#send(frame('R', u32(timeoutMs), Buffer.from(request)))
  }

  /** Convenience: one method call; throws on a JSON-RPC error. */
  async call(method, params = [], options) {
    const reply = JSON.parse(await this.rpc(JSON.stringify({ jsonrpc: '2.0', id: 1, method, params }), options))
    if (reply.error) throw Object.assign(new Error(reply.error.message), { code: reply.error.code, data: reply.error.data })
    return reply.result
  }

  /** A live copy of this chain as of the requests already sent to it. */
  async branch() {
    const { token, chain, cancel } = this.#hub.expect()
    try {
      await this.#send(frame('B', Buffer.from(token, 'latin1')))
    } catch (err) {
      cancel(err)
      throw err
    }
    return chain
  }

  /**
   * Run `fn(branch, item, index)` for every item, each on a fresh branch of
   * the current state, `lanes` at a time. Returns allSettled-style results in
   * item order. Lanes fork in their own processes, so branching is parallel.
   */
  async each(items, fn, { lanes = 1 } = {}) {
    const results = new Array(items.length)
    let next = 0
    const run = async () => {
      const lane = await this.branch()
      try {
        while (next < items.length) {
          const i = next++
          let branch
          try {
            branch = await lane.branch()
            results[i] = { status: 'fulfilled', value: await fn(branch, items[i], i) }
          } catch (reason) {
            results[i] = { status: 'rejected', reason }
          } finally {
            branch?.close()
          }
        }
      } finally {
        lane.close()
      }
    }
    await Promise.all(Array.from({ length: Math.min(lanes, items.length) }, run))
    return results
  }

  /** Ends this chain only. Its parent and its own branches keep running. */
  close() {
    this.#fail(new BranchError('GONE', 'chain is closed'))
    this.#socket.destroy()
  }

  #send(data) {
    if (this.#gone) return Promise.reject(this.#gone)
    return new Promise((resolve, reject) => {
      this.#pending.push({ resolve, reject })
      this.#socket.ref()
      this.#socket.write(data)
    })
  }

  #fail(err) {
    if (this.#gone) return
    this.#gone = err
    for (const p of this.#pending.splice(0)) p.reject(err)
  }

  _onFrame(type, payload) {
    if (type === 'd') return this.#fail(new BranchError('DEADLINE', 'request exceeded timeoutMs; this branch was stopped'))
    const p = this.#pending.shift()
    if (!p) return
    if (this.#pending.length === 0) this.#socket.unref()
    if (type === 'r') p.resolve(payload.toString('utf8'))
    else if (type === 'n') p.resolve(null)
    else if (type === 'b') p.resolve(payload.readUInt32LE(0))
    else p.reject(new BranchError('REFUSED', payload.toString('utf8')))
  }

  _onClose() {
    this.#fail(new BranchError('GONE', 'chain process ended unexpectedly'))
  }
}
