// NDJSON bridge to helper/guide.ps1.
//
// The helper is a single-threaded STA PowerShell process drawing two WPF
// windows: a full-screen click-through pointer overlay and a non-activating
// guide card. Node talks to it line by line:
//
//   -> {"id":1,"cmd":"point","args":{"x":100,"y":200}}
//   <- {"id":1,"ok":true,"result":{"shown":true,"x":100,"y":200}}
//   <- {"event":"guide-done","requestId":2,"step":2,"total":2,"elapsedMs":8300}
//
// `guide` resolves on the terminal event whose requestId matches. The helper
// enforces the deadline itself, so the card cannot outlive its timeout even if
// this process disappears; the extra guard below only covers a lost event.

import { spawn } from 'node:child_process'
import { createInterface } from 'node:readline'

const START_TIMEOUT_MS = 25000
const GUARD_MARGIN_MS = 15000

const TERMINAL_EVENTS = new Set(['guide-done', 'guide-skipped', 'guide-timeout', 'guide-cancelled'])
const TERMINAL_STATUS = {
  'guide-done': 'done',
  'guide-skipped': 'skipped',
  'guide-timeout': 'timeout',
  'guide-cancelled': 'cancelled',
}

export class GuideFailedError extends Error {
  constructor(message, reason = 'guide-failed') {
    super(message)
    this.name = 'GuideFailedError'
    this.reason = reason
  }
}

function defaultPowershellPath() {
  const root = process.env.SystemRoot || 'C:\\Windows'
  return `${root}\\System32\\WindowsPowerShell\\v1.0\\powershell.exe`
}

export function createGuideBridge(options = {}) {
  const helperPath = options.helperPath
  const powershellPath = options.powershellPath || defaultPowershellPath()
  const log = options.log || (() => {})
  const onEvent = options.onEvent || (() => {})

  let child = null
  let startPromise = null
  let startTimer = null
  let startSettled = null
  let nextId = 1
  let disposed = false
  let info = { running: false, pid: null, dpi: null, screen: null }

  const pending = new Map()
  const waiters = new Map()
  const watchers = new Set()

  function settleWaiter(id, value) {
    const settle = waiters.get(id)
    if (!settle) return
    waiters.delete(id)
    settle(value)
  }

  function rejectAll(error) {
    for (const [, entry] of pending) entry.reject(error)
    pending.clear()
    for (const id of [...waiters.keys()]) settleWaiter(id, { status: 'error', error: error.message })
    if (startSettled) {
      startSettled.reject(error)
      startSettled = null
    }
    startPromise = null
  }

  function handleLine(line) {
    const text = line.trim()
    if (!text) return
    let message
    try {
      message = JSON.parse(text)
    } catch {
      log(`guide: non-JSON output ${text.slice(0, 200)}`)
      return
    }
    if (message && message.event) {
      if (message.event === 'ready') {
        info = {
          running: true,
          pid: message.pid ?? null,
          dpi: message.dpi ?? null,
          screen: message.screen ?? null,
        }
        if (startTimer) clearTimeout(startTimer)
        startTimer = null
        if (startSettled) startSettled.resolve(info)
        startSettled = null
        startPromise = null
      }
      if (TERMINAL_EVENTS.has(message.event) && message.requestId != null) {
        settleWaiter(message.requestId, {
          status: TERMINAL_STATUS[message.event],
          step: message.step ?? null,
          total: message.total ?? null,
          elapsedMs: message.elapsedMs ?? null,
        })
      }
      for (const watcher of watchers) {
        try {
          watcher(message)
        } catch {}
      }
      try {
        onEvent(message)
      } catch {}
      return
    }
    const entry = pending.get(message.id)
    if (!entry) {
      if (message.ok === false && message.id != null) {
        settleWaiter(message.id, { status: 'error', error: String(message.error || 'guide helper error') })
      }
      return
    }
    pending.delete(message.id)
    if (message.ok) entry.resolve(message.result)
    else entry.reject(new GuideFailedError(String(message.error || 'guide helper error')))
  }

  function writeLine(message) {
    if (disposed) throw new GuideFailedError('引导桥接已关闭')
    if (!child || !child.stdin.writable) throw new GuideFailedError('引导进程未运行')
    child.stdin.write(`${JSON.stringify(message)}\n`)
  }

  function send(cmd, args) {
    const id = nextId++
    const promise = new Promise((resolve, reject) => {
      pending.set(id, { resolve, reject, cmd })
      try {
        writeLine({ id, cmd, args: args || {} })
      } catch (error) {
        pending.delete(id)
        reject(error instanceof GuideFailedError ? error : new GuideFailedError(`写入引导进程失败：${error.message}`))
      }
    })
    promise.catch(() => {})
    return { id, promise }
  }

  function start() {
    if (child && info.running) return Promise.resolve(info)
    if (startPromise) return startPromise
    startPromise = new Promise((resolve, reject) => {
      startSettled = { resolve, reject }
    })
    const proc = spawn(
      powershellPath,
      ['-NoProfile', '-NoLogo', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', helperPath],
      { windowsHide: true, stdio: ['pipe', 'pipe', 'pipe'] },
    )
    child = proc
    createInterface({ input: proc.stdout }).on('line', handleLine)
    proc.stderr.on('data', (chunk) => {
      const text = String(chunk).trim()
      if (text) log(`guide stderr: ${text.slice(0, 400)}`)
    })
    proc.on('error', (error) => {
      rejectAll(new GuideFailedError(`引导进程启动失败：${error.message}`))
    })
    proc.on('exit', (code) => {
      info = { running: false, pid: null, dpi: null, screen: null }
      if (child === proc) child = null
      rejectAll(new GuideFailedError(`引导进程已退出（code=${code}）`))
    })
    startTimer = setTimeout(() => {
      rejectAll(new GuideFailedError('引导进程 25 秒内没有就绪'))
      try {
        proc.kill()
      } catch {}
    }, START_TIMEOUT_MS)
    startTimer.unref?.()
    return startPromise
  }

  async function request(cmd, args) {
    await start()
    return send(cmd, args).promise
  }

  async function configure(config) {
    return request('config', config)
  }

  async function point(args) {
    return request('point', args)
  }

  async function guide(args, timeoutMs) {
    await start()
    const id = nextId++
    const startedAt = Date.now()
    const requested = Number(args?.timeoutMs) > 0
      ? Number(args.timeoutMs)
      : Number(timeoutMs) > 0
        ? Number(timeoutMs)
        : 600000
    return await new Promise((resolve) => {
      let settled = false
      const settle = (value) => {
        if (settled) return
        settled = true
        clearTimeout(guard)
        waiters.delete(id)
        resolve({ ...value, elapsedMs: value.elapsedMs ?? Date.now() - startedAt })
      }
      const guard = setTimeout(() => {
        try {
          send('cancel', {}).promise.catch(() => {})
        } catch {}
        settle({ status: 'timeout', reason: 'bridge-guard' })
      }, requested + GUARD_MARGIN_MS)
      guard.unref?.()
      waiters.set(id, settle)
      try {
        // The helper owns the deadline, so it must receive the same limit the
        // guard uses. Callers may pass it either inside args or separately.
        writeLine({ id, cmd: 'guide', args: { ...(args || {}), timeoutMs: requested } })
      } catch (error) {
        settle({ status: 'error', error: error.message })
      }
    })
  }

  async function clear() {
    return request('clear', {})
  }

  async function status() {
    return request('status', {})
  }

  function state() {
    return {
      running: Boolean(child) && info.running,
      pid: info.pid,
      dpi: info.dpi,
      screen: info.screen,
      pending: pending.size,
      waiters: waiters.size,
      helper: helperPath,
    }
  }

  function dispose() {
    disposed = true
    try {
      if (child && child.stdin.writable) {
        child.stdin.write(`${JSON.stringify({ id: nextId++, cmd: 'quit', args: {} })}\n`)
      }
    } catch {}
    const proc = child
    setTimeout(() => {
      if (proc) {
        try {
          proc.kill()
        } catch {}
      }
    }, 400).unref?.()
    rejectAll(new GuideFailedError('引导桥接已关闭'))
  }

  return { start, configure, point, guide, clear, status, state, dispose }
}
