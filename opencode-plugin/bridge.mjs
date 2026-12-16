import { execFile } from "node:child_process"
import { promisify } from "node:util"
import { setTimeout as delay } from "node:timers/promises"

const exec = promisify(execFile)

export function currentSessionID(context) {
  const route = context.ui.router.current()
  return route.type === "session" && /^ses[a-zA-Z0-9_-]+$/.test(route.sessionID ?? "")
    ? route.sessionID : null
}

export async function startBridge(context) {
  const pane = process.env.TMUX_PANE
  if (!process.env.TMUX || !/^%[0-9]+$/.test(pane ?? "")) return
  const socket = process.env.TMUX.split(",")[0]
  const tmux = async (...args) => (await exec("tmux", ["-S", socket, ...args], { timeout: 2000 })).stdout.trim()
  let session
  try {
    const prefix = await tmux("show-option", "-gqv", "@opencode_session_prefix") || "opencode-"
    const info = await tmux("display-message", "-p", "-t", pane, "#{session_id}\t#{session_name}")
    const [id, name] = info.split("\t")
    if (!name?.startsWith(prefix)) return
    session = id
  } catch {
    return
  }

  let stopped = false
  let running = false
  let pending = Promise.resolve()
  let lastFocus
  const owner = `${process.pid}:${Math.random().toString(36).slice(2)}`
  const option = (key) => tmux("show-option", "-qv", "-t", session, key)
  const set = (key, value) => tmux("set-option", "-t", session, key, value)
  try {
    await set("@opencode_session_bridge", `2:${Date.now()}:${owner}`)
  } catch {
    return
  }

  async function tick() {
    if (running || stopped) return
    running = true
    try {
      await set("@opencode_session_bridge", `2:${Date.now()}:${owner}`)
      const raw = await option("@opencode_session_request")
      if (raw) {
        let request
        try { request = JSON.parse(raw) } catch { request = null }
        const token = request?.token
        if (typeof token === "string" && token.length > 0) {
          let result = { token, ok: false }
          try {
            if (request.action !== "open" || !/^ses[a-zA-Z0-9_-]+$/.test(request.sessionID ?? "")) {
              throw new Error("Invalid open request")
            }
            await context.client.session.get({ sessionID: request.sessionID })
            if (stopped || await option("@opencode_session_request") !== raw) return
            if (context.ui.tabs.enabled()) context.ui.tabs.focus(request.sessionID)
            context.ui.router.navigate({ type: "session", sessionID: request.sessionID })
            for (let attempt = 0; attempt < 20 && currentSessionID(context) !== request.sessionID; attempt++) {
              await delay(50)
            }
            if (currentSessionID(context) !== request.sessionID) throw new Error("TUI did not open conversation")
            if (stopped || await option("@opencode_session_request") !== raw) return
            await set("@opencode_session_id", request.sessionID)
            lastFocus = request.sessionID
            result = { token, ok: true }
          } catch (error) {
            result.error = error instanceof Error ? error.message : String(error)
          }
          if (await option("@opencode_session_request") === raw) {
            await set("@opencode_session_request_result", JSON.stringify(result))
            await tmux("set-option", "-u", "-t", session, "@opencode_session_request")
          }
        }
      }
      const id = currentSessionID(context)
      if (id !== lastFocus) {
        if (id) await set("@opencode_session_id", id)
        else await tmux("set-option", "-u", "-t", session, "@opencode_session_id")
        lastFocus = id
      }
    } catch {
      // A destroyed tmux session or unavailable server must not interrupt the TUI.
    } finally {
      running = false
    }
  }
  pending = tick()
  const timer = setInterval(() => { if (!running) pending = tick() }, 300)
  return async () => {
    stopped = true
    clearInterval(timer)
    await pending
    if ((await option("@opencode_session_bridge").catch(() => ""))?.endsWith(`:${owner}`)) {
      await tmux("set-option", "-u", "-t", session, "@opencode_session_bridge").catch(() => {})
    }
  }
}
