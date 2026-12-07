// Adaptive LiveView browser runtime.
//
// The runtime contains no user-facing text. It exposes its state as data
// attributes and reads optional labels from `data-adaptive-labels`, which the
// `<.adaptive_region>` component renders (translatable with Gettext).

const storeName = "journals"
const requestTimeout = 5_000
const capacityProbeDelay = 10_000
const authProbeDelay = 30_000
const resumeSpread = 1_500
const maxRetryDelay = 30_000
const journalTTL = 7 * 24 * 60 * 60 * 1_000
const terminal = new Set(["committed", "rejected", "conflict"])
const pageStart = typeof performance === "object" && performance.timeOrigin
  ? performance.timeOrigin
  : Date.now()

let database
let memoryMode = false
const memoryStore = new Map()
const regions = new Set()
const rootSelector = "[phx-hook=AdaptiveLiveView]"
const ownedSelector = [
  "[data-adaptive-text]", "[data-adaptive-list]", "[data-adaptive-mode]",
  "[data-adaptive-status]", "[data-adaptive-pending]", "[data-adaptive-error]"
].join(",")

function copyAttributes(from, to, names) {
  for (const name of names) {
    if (from.hasAttribute(name)) to.setAttribute(name, from.getAttribute(name))
    else to.removeAttribute(name)
  }
}

// LiveView keeps patching the whole page. The elements the runtime renders
// carry phx-update="ignore" (set in the browser), so morphdom skips their
// content; LiveView still syncs their data-* attributes, so the runtime's own
// attributes are copied onto the incoming element first. `onPatchEnd` then
// renders the new canonical state.
function preserveRendered(from, to) {
  if (!(from instanceof HTMLElement) || !(to instanceof HTMLElement) || !from.closest(rootSelector)) return
  if (from.matches(rootSelector)) {
    copyAttributes(from, to, ["data-adaptive-ready", "data-mode", "data-status", "data-storage", "data-pending"])
    return
  }
  if (from.hasAttribute("data-adaptive-until-mounted") && !from.disabled) to.removeAttribute("disabled")
  if (from.hasAttribute("data-adaptive-toggle")) copyAttributes(from, to, ["aria-pressed"])
  if (from.matches(ownedSelector)) copyAttributes(from, to, ["data-mode", "data-status", "data-reason"])
}

function installDomCallbacks(liveSocket) {
  const callbacks = liveSocket?.domCallbacks
  if (!callbacks || callbacks.adaptiveLiveView) return
  const beforeUpdated = callbacks.onBeforeElUpdated
  const patchEnd = callbacks.onPatchEnd
  callbacks.onBeforeElUpdated = (from, to) => {
    beforeUpdated?.(from, to)
    preserveRendered(from, to)
  }
  callbacks.onPatchEnd = container => {
    patchEnd?.(container)
    for (const region of regions) region.updated()
  }
  callbacks.adaptiveLiveView = true
}

function openDatabase() {
  if (memoryMode) return Promise.reject(new Error("IndexedDB unavailable"))
  if (!database) {
    database = new Promise((resolve, reject) => {
      if (typeof indexedDB === "undefined") throw new Error("IndexedDB unavailable")
      const request = indexedDB.open("adaptive-live-view", 1)
      let blocked = false
      request.onupgradeneeded = () => request.result.createObjectStore(storeName, { keyPath: "scope" })
      request.onblocked = () => {
        blocked = true
        reject(new Error("Journal upgrade blocked"))
      }
      request.onerror = () => reject(request.error)
      request.onsuccess = () => {
        if (blocked) return request.result.close()
        request.result.onversionchange = () => {
          request.result.close()
          database = undefined
        }
        pruneStale(request.result)
        resolve(request.result)
      }
    }).catch(error => {
      // Private browsing, a denied permission or a blocked upgrade: keep the
      // journal in memory for the lifetime of this page instead of failing.
      memoryMode = true
      database = undefined
      throw error
    })
  }
  return database
}

// Journals hold canonical state and drafts. Drop the idle ones so they do not
// accumulate on shared devices.
function pruneStale(db) {
  try {
    const cutoff = Date.now() - journalTTL
    const tx = db.transaction(storeName, "readwrite")
    tx.objectStore(storeName).openCursor().onsuccess = event => {
      const cursor = event.target.result
      if (!cursor) return
      const { records = [], events = [], lease, updatedAt = 0 } = cursor.value
      if (!records.length && !events.length && !lease && updatedAt < cutoff) cursor.delete()
      cursor.continue()
    }
  } catch {
    // Pruning is best effort.
  }
}

// A new journal starts above any revision a previous journal for the same
// scope could have reached, so open pages never mistake it for an old one.
function emptySnapshot(scope) {
  return { scope, revision: Date.now(), records: [] }
}

function applyUpdate(snapshot, update) {
  const result = update?.(snapshot)
  if (result !== undefined) {
    snapshot.revision += 1
    snapshot.updatedAt = Date.now()
  }
  return result
}

async function journal(scope, update) {
  let db
  try {
    db = await openDatabase()
  } catch {
    return memoryJournal(scope, update)
  }
  return new Promise((resolve, reject) => {
    const tx = update
      ? db.transaction(storeName, "readwrite", { durability: "strict" })
      : db.transaction(storeName, "readonly")
    const store = tx.objectStore(storeName)
    const get = store.get(scope)
    let snapshot
    let result
    let updateError
    tx.oncomplete = () => resolve({ snapshot, result })
    tx.onabort = () => reject(updateError || tx.error || new Error("Journal transaction aborted"))
    get.onsuccess = () => {
      try {
        snapshot = get.result || emptySnapshot(scope)
        result = applyUpdate(snapshot, update)
        if (result !== undefined) store.put(snapshot)
      } catch (error) {
        updateError = error
        tx.abort()
      }
    }
  })
}

function memoryJournal(scope, update) {
  const stored = memoryStore.get(scope)
  const snapshot = stored ? structuredClone(stored) : emptySnapshot(scope)
  const result = applyUpdate(snapshot, update)
  if (result !== undefined) memoryStore.set(scope, structuredClone(snapshot))
  return { snapshot, result }
}

/**
 * Deletes local journals, for example on logout. Pass `except` to keep the
 * scopes of the current session. Open regions reload their journal.
 */
export async function clearJournals({ except = [] } = {}) {
  const keep = new Set(except)
  for (const scope of memoryStore.keys()) {
    if (!keep.has(scope)) memoryStore.delete(scope)
  }
  try {
    const db = await openDatabase()
    await new Promise((resolve, reject) => {
      const tx = db.transaction(storeName, "readwrite")
      tx.objectStore(storeName).openCursor().onsuccess = event => {
        const cursor = event.target.result
        if (!cursor) return
        if (!keep.has(cursor.key)) cursor.delete()
        cursor.continue()
      }
      tx.oncomplete = resolve
      tx.onabort = () => reject(tx.error || new Error("Journal clear aborted"))
    })
  } catch (error) {
    if (!memoryMode) throw error
  } finally {
    try {
      const channel = new BroadcastChannel("adaptive-live-view")
      channel.postMessage({ cleared: true })
      channel.close()
    } catch {
      // Other tabs pick the change up on their next refresh.
    }
  }
}

function pendingOf(snapshot) {
  return snapshot.records.length + (snapshot.events?.length || 0)
}

function stateVersion(state) {
  return Number.isSafeInteger(state?.version) && state.version >= 0 ? state.version : -1
}

function readJSON(value) {
  try {
    return JSON.parse(value)
  } catch {
    return null
  }
}

function operationId() {
  return crypto.randomUUID?.() || Array.from(crypto.getRandomValues(new Uint8Array(16)),
    byte => byte.toString(16).padStart(2, "0")).join("")
}

function selectAction(manifest, action) {
  return action && Object.hasOwn(manifest, action) ? manifest[action] : undefined
}

// Adds between 0 and `spread` (default: the delay itself) to a minimum delay,
// so clients that receive the same hint do not retry in the same instant.
function jittered(delay, spread = delay) {
  return delay > 0 || spread > 0 ? delay + Math.random() * spread : 0
}

function backoff(base, attempt) {
  return Math.min(maxRetryDelay, base * 2 ** Math.max(0, attempt - 1))
}

function formatLabel(labels, code, params = {}) {
  if (!labels || !code || !Object.hasOwn(labels, code) || typeof labels[code] !== "string") return ""
  return labels[code].replace(/\{(\w+)\}/g, (match, key) =>
    Object.hasOwn(params, key) ? String(params[key]) : match)
}

// Applies RFC 6902 operations (add, remove, replace) to a copy of `state`.
// Throws on a path that does not exist, so the caller can ask for a full copy.
function applyPatch(state, ops) {
  const root = { value: structuredClone(state) }
  for (const { op, path, value } of ops) {
    const keys = ["value", ...path.split("/").slice(1).map(key => key.replace(/~1/g, "/").replace(/~0/g, "~"))]
    const last = keys.pop()
    let parent = root
    for (const key of keys) {
      if (parent === null || typeof parent !== "object" || !Object.hasOwn(parent, key)) {
        throw new Error(`Patch path not found: ${path}`)
      }
      parent = parent[key]
    }
    if (Array.isArray(parent)) {
      const index = last === "-" ? parent.length : Number(last)
      if (!Number.isInteger(index) || index < 0 || index > parent.length) throw new Error(`Bad index: ${path}`)
      if (op === "add") parent.splice(index, 0, value)
      else if (op === "remove" && index < parent.length) parent.splice(index, 1)
      else if (op === "replace" && index < parent.length) parent[index] = value
      else throw new Error(`Bad operation: ${op} ${path}`)
    } else if (parent !== null && typeof parent === "object") {
      if (["__proto__", "constructor", "prototype"].includes(last)) throw new Error(`Unsafe path: ${path}`)
      if (op === "add" || op === "replace") parent[last] = value
      else if (op === "remove" && Object.hasOwn(parent, last)) delete parent[last]
      else throw new Error(`Bad operation: ${op} ${path}`)
    } else {
      throw new Error(`Patch path not found: ${path}`)
    }
  }
  return root.value
}

function project(state, records, manifest) {
  const projection = Object.assign(Object.create(null), state)
  const appendIds = new Map()
  for (const { operation, settled: settledRecord } of records) {
    const action = selectAction(manifest, operation.action)
    if (!action) continue
    const { field } = action
    if (action.projection === "append") {
      if (!appendIds.has(field)) {
        projection[field] = [...(projection[field] || [])]
        appendIds.set(field, new Set(projection[field].flatMap(item => [item.id, item.op_id])))
      }
      if (!appendIds.get(field).has(operation.op_id)) {
        projection[field].push({ id: operation.op_id, value: operation.payload.value, pending: !settledRecord })
      }
    } else if (action.projection === "set" || action.projection === "toggle") {
      projection[field] = operation.payload.value
    }
  }
  return projection
}

class AdaptiveRegion {
  constructor(hook) {
    this.hook = hook
    this.el = hook.el
    this.scope = this.el.dataset.adaptiveScope
    this.connected = true
    this.listeners = new AbortController()
    this.snapshot = { revision: -1, records: [] }
    this.state = {}
    this.inFlight = new Set()
    // Committed operations stay projected until the canonical state that
    // contains them arrives, so the page never flashes the old value.
    this.settled = []
    this.needState = false
    this.validation = new Map()
    this.writes = 0
    this.failures = 0
    this.retryStreak = 0
    this.capacityRevision = 0
    this.retryAt = 0
    this.authRetryAt = 0
    this.unauthorized = false
    this.notice = null
    this.lastStatus = "ready"
    this.raw = {}
    installDomCallbacks(hook.liveSocket)
    regions.add(this)
    // The data attribute holds the state of the first render only; after that
    // patches update it. This property reads the current canonical state.
    Object.defineProperty(this.el, "adaptiveState", { get: () => this.state, configurable: true })
    this.readAttributes()
    this.acceptBudget(readJSON(this.el.dataset.adaptiveBudget))
    try {
      this.channel = typeof BroadcastChannel === "function"
        ? new BroadcastChannel("adaptive-live-view")
        : null
    } catch {
      this.channel = null
    }
    this.listen(this.channel, "message", event => {
      if (event.data?.cleared) {
        this.snapshot = { revision: -1, records: [] }
        this.refresh()
      } else if (event.data === this.scope) {
        this.refresh()
      }
    })
    for (const type of ["click", "input", "change", "submit"]) {
      this.listen(this.el, type, event => {
        // A stopped adaptive submit never reaches Phoenix's delegated listener.
        this.handleInput(event).catch(() => this.storageFailed())
      }, true)
    }
    this.listen(window, "offline", () => this.transportChanged(this.connected))
    this.listen(window, "online", () => this.transportChanged(this.connected))
    this.listen(window, "focus", () => {
      this.authRetryAt = 0
      this.refresh()
    })
    this.capacityRef = hook.handleEvent("adaptive:capacity", response => {
      this.capacityRevision += 1
      this.acceptBudget(response.budget || response)
      this.failures = 0
      this.render()
      this.schedule()
    })
    this.forElements("until-mounted", el => {
      el.disabled = false
    })
    this.render()
    this.refresh()
  }

  listen(target, type, listener, capture = false) {
    target?.addEventListener(type, listener, { capture, signal: this.listeners.signal })
  }

  // Parses an attribute only when its text changed since the last patch.
  attribute(name) {
    const raw = this.el.dataset[name]
    if (this.raw[name] === undefined || this.raw[name].text !== raw) {
      this.raw[name] = { text: raw, value: readJSON(raw) }
    }
    return this.raw[name].value
  }

  readAttributes() {
    this.manifest = this.attribute("adaptiveManifest") || {}
    this.labels = this.attribute("adaptiveLabels") || {}
    this.defer = this.attribute("adaptiveDefer")
    if (this.defer && !this.originalPush) this.installInterceptor()
    this.acceptState(this.attribute("adaptiveState"))
    this.acceptPatch(this.attribute("adaptivePatch"))
  }

  // Native LiveView events all go through View.pushWithReply (view.ts in
  // phoenix_live_view). Wrapping it lets the runtime keep a phx-submit or
  // phx-click in the journal while the node is degraded or the page is
  // offline, and replay it to the same handle_event later. This relies on
  // LiveView internals (`hook.__view()`, `pushWithReply`): a LiveView upgrade
  // can change them, which the browser tests detect.
  installInterceptor() {
    const view = typeof this.hook.__view === "function" ? this.hook.__view() : null
    if (!view || typeof view.pushWithReply !== "function") {
      this.el.dataset.adaptiveDeferUnsupported = "true"
      return
    }
    if (!view.adaptiveOriginalPush) {
      const original = view.pushWithReply.bind(view)
      view.adaptiveOriginalPush = original
      view.pushWithReply = (refGenerator, kind, payload) =>
        view.adaptiveRegion?.intercept(refGenerator, kind, payload, original) ??
          original(refGenerator, kind, payload)
    }
    view.adaptiveRegion = this
    this.view = view
    this.originalPush = view.adaptiveOriginalPush
  }

  // Returns a promise when the event is queued, null to let LiveView send it.
  intercept(refGenerator, kind, payload, original) {
    if (kind !== "event" || !this.shouldDefer(payload)) return null
    // The ref generator is not called, so LiveView never locks the form or
    // button: the page stays usable while the event waits.
    return this.queueEvent(payload).then(
      () => ({ type: "ok", resp: {}, reply: null, ref: null }),
      () => original(refGenerator, kind, payload)
    )
  }

  shouldDefer(payload) {
    const defer = this.defer
    if (!defer || this.destroyed || !payload || typeof payload.event !== "string") return false
    // Component events carry a cid that can change after a reconnection.
    if (typeof payload.cid === "number" || payload.uploads) return false
    if (payload.type === "form") {
      // phx-change carries meta._target; only submits are queued.
      if (payload.meta && Object.hasOwn(payload.meta, "_target")) return false
    } else if (payload.type !== "click") {
      return false
    }
    if (defer.except?.includes(payload.event)) return false
    if (defer.events !== "all" && !defer.events?.includes(payload.event)) return false
    // Once something waits, later events queue too, to keep their order.
    return !this.online() || this.mode() === "degraded" || (this.snapshot.events?.length || 0) > 0
  }

  async queueEvent(payload) {
    if (!this.scope) throw new Error("Adaptive scope required")
    const op = operationId()
    const queued = structuredClone(payload)
    if (queued.type === "form") {
      queued.meta = { ...(queued.meta || {}), _adaptive_op: op }
    } else {
      const value = queued.value && typeof queued.value === "object" ? queued.value : {}
      queued.value = { ...value, _adaptive_op: op }
    }
    this.writes += 1
    this.render()
    try {
      const { snapshot } = await journal(this.scope, entry => {
        entry.events = entry.events || []
        entry.events.push({ op_id: op, payload: queued, at: Date.now() })
        return true
      })
      this.lastStatus = "saved"
      this.notice = null
      this.acceptSnapshot(snapshot, true)
      this.schedule()
    } finally {
      this.writes -= 1
      this.render()
    }
  }

  // Replays queued native events in order, in one batch, under the journal
  // lease shared by the tabs of this scope. The server runs the whole batch in
  // one turn of the LiveView process, with a single render.
  async replayEvents() {
    const lease = operationId()
    const done = new Set()
    let busy = false
    const { snapshot, result: claim } = await this.syncJournal(entry => {
      if (entry.lease?.expires > Date.now() || !entry.events?.length) return
      entry.lease = { token: lease, expires: Date.now() + requestTimeout + 2_500 }
      return entry.events.slice(0, Math.max(1, Math.min(this.budget.limit, 8)))
    })
    this.acceptSnapshot(snapshot)
    if (!claim) {
      if (snapshot.lease) this.retryAt = Date.now() + jittered(500, 250)
      return
    }
    try {
      this.inFlight = new Set(claim.map(event => event.op_id))
      this.render()
      const reply = await this.request("adaptive:replay", {
        events: claim.map(({ op_id, payload }) => ({
          op_id, event: payload.event, type: payload.type, value: payload.value, meta: payload.meta
        }))
      })
      if (reply?.adaptive === "busy") {
        busy = true
        if (reply.budget) this.acceptBudget(reply.budget)
      } else if (Array.isArray(reply?.results)) {
        // done: applied now; duplicate: applied before (the ACK was lost)
        for (const { op_id, status } of reply.results) {
          if (status === "done" || status === "duplicate" || status === "invalid") done.add(op_id)
        }
      } else {
        throw new Error(`Replay failed: ${reply?.error || "no reply"}`)
      }
    } finally {
      try {
        const released = await this.syncJournal(entry => {
          if (entry.lease?.token !== lease) return
          delete entry.lease
          entry.events = (entry.events || []).filter(event => !done.has(event.op_id))
          return true
        })
        this.acceptSnapshot(released.snapshot, released.result)
      } catch {
        // The lease expires if its release cannot be persisted.
      }
    }
    if (done.size) this.lastStatus = "confirmed"
    this.retryStreak = busy ? this.retryStreak + 1 : 0
    const pacing = busy ? backoff(300, this.retryStreak) : this.mode() === "recovery" ? 250 : 0
    this.retryAt = Math.max(this.retryAt, Date.now() + jittered(pacing))
  }

  // A patch applies only to the version it was computed from. A patch that
  // skips ahead means one was missed: ask the server for the full state.
  acceptPatch(patch) {
    if (!patch || !Array.isArray(patch.ops) || !Number.isSafeInteger(patch.to)) return
    const current = stateVersion(this.state)
    if (patch.from === current) {
      try {
        this.state = applyPatch(this.state, patch.ops)
        this.dropSettled()
      } catch {
        this.requestState()
      }
    } else if (patch.to > current) {
      this.requestState()
    }
  }

  requestState() {
    this.needState = true
    this.schedule()
  }

  dropSettled() {
    const version = stateVersion(this.state)
    this.settled = this.settled.filter(entry => entry.version >= version)
  }

  // Without a newer canonical state (an app that does not re-render after its
  // own changes), settled operations would hide drift: fetch the state.
  checkSettled() {
    if (this.settled.some(entry => Date.now() - entry.at >= 3_000)) {
      this.settled = []
      this.requestState()
      this.render()
    }
  }

  label(code, params) {
    return formatLabel(this.labels, code, params)
  }

  acceptState(state) {
    if (stateVersion(state) >= 0 && stateVersion(state) >= stateVersion(this.state)) {
      this.state = state
      this.dropSettled()
    }
  }

  acceptBudget(budget) {
    if (!budget || !["normal", "degraded", "recovery"].includes(budget.mode) ||
      !Number.isInteger(budget.limit) || budget.limit < 0) return
    if (Number.isSafeInteger(budget.revision) && budget.revision < (this.budget?.revision ?? 0)) return
    const resumed = this.budget?.mode === "degraded" && budget.mode !== "degraded"
    this.budget = budget
    let delay = jittered(Math.max(0, budget.retry_after_ms || 0))
    // Every page receives the resume signal at once: spread their first sync.
    if (resumed) delay = Math.max(delay, jittered(50, resumeSpread))
    this.retryAt = Date.now() + delay
    if (budget.mode === "degraded") {
      this.recovering = true
      this.retryAt = Math.max(this.retryAt, Date.now() + jittered(capacityProbeDelay, capacityProbeDelay / 2))
    }
  }

  async refresh() {
    try {
      if (!this.scope) throw new Error("Adaptive scope required")
      const { snapshot } = await journal(this.scope)
      if (!this.ready && pendingOf(snapshot)) this.recovering = true
      this.acceptSnapshot(snapshot)
      this.ready = true
      this.render()
      this.schedule()
    } catch {
      this.ready = true
      this.storageFailed()
      this.schedule()
    }
  }

  acceptSnapshot(snapshot, broadcast = false) {
    if (broadcast) this.channel?.postMessage(this.scope)
    if (this.destroyed || snapshot.revision < this.snapshot.revision) return
    if (pendingOf(this.snapshot) && !pendingOf(snapshot)) {
      this.lastStatus = "confirmed"
      if (this.budget?.mode === "normal") this.recovering = false
    }
    this.snapshot = snapshot
    // A state cached before this page loaded may predate a server reset: the
    // server-rendered state wins over it.
    if ((snapshot.stateAt ?? 0) >= pageStart || stateVersion(this.state) < 0) {
      this.acceptState(snapshot.state)
    }
    const failure = snapshot.failure
    if (failure && this.shownFailure !== failure.operation.op_id) {
      this.shownFailure = failure.operation.op_id
      this.restoreFailedValue(failure.operation)
    }
    this.render()
  }

  async handleInput(event) {
    if (event.type === "submit" && event.target instanceof HTMLFormElement) {
      return this.handleAction(event, event.target)
    }
    if (!(event.target instanceof Element)) return
    const el = event.target.closest("[data-adaptive-event], [data-adaptive-server-only]")
    if (el && this.el.contains(el) && !(el instanceof HTMLFormElement)) {
      return this.handleAction(event, el)
    }
  }

  async handleAction(event, el) {
    const action = el.dataset.adaptiveEvent
    const rule = selectAction(this.manifest, action)
    if (rule?.mode === "server_only" || el.hasAttribute("data-adaptive-server-only")) {
      if (!this.online()) {
        this.stopEvent(event)
        this.notice = "server_only_offline"
        this.render()
      }
      return
    }
    if (!rule || ((event.type === "input" || event.type === "change") && rule.mode !== "local_only") ||
      (event.type === "click" && rule.projection === "required")) return

    if (rule.mode !== "deferred" && rule.mode !== "local_only") return
    this.stopEvent(event)
    this.notice = null
    const form = el instanceof HTMLFormElement ? el : null
    const control = form?.elements.namedItem(rule.input) || el
    const initial = control.value
    const value = rule.projection === "toggle" ? false : typeof initial === "string" ? initial.trim() : ""
    const invalid = typeof value === "string" && (!value || Array.from(value).length > (rule.max_length || Infinity))
    if (invalid) {
      this.validation.set(rule.field, value
        ? { reason: "too_long", params: { max: rule.max_length } }
        : { reason: "required", params: {} })
    } else {
      this.validation.delete(rule.field)
    }
    this.render()
    if (invalid || rule.mode === "local_only") return

    const target = el.dataset.adaptiveTarget || "default"
    const operation = {
      op_id: operationId(),
      action,
      target_id: target,
      payload: { value },
      base_version: Math.max(0, stateVersion(this.state)),
      schema_version: 1
    }
    const coalesce = rule.coalesce ? JSON.stringify([action, target, rule.coalesce]) : null
    this.writes += 1
    this.localError = null
    this.render()
    try {
      if (!this.scope) throw new Error("Adaptive scope required")
      const { snapshot } = await journal(this.scope, entry => {
        if (rule.projection === "toggle") {
          const base = stateVersion(entry.state) > stateVersion(this.state) ? entry.state : this.state
          operation.payload.value = !project(base, [...this.settled, ...entry.records], this.manifest)[rule.field]
        }
        if (coalesce) entry.records = entry.records.filter(record => record.sent || record.coalesce !== coalesce)
        entry.records.push({ operation, coalesce, sent: false })
        if (entry.failure?.operation.action === action && entry.failure.operation.target_id === target) {
          delete entry.failure
        }
        return true
      })
      this.lastStatus = "saved"
      this.acceptSnapshot(snapshot, true)
      if (rule.projection === "append" && form && control.value === initial) control.value = ""
      this.schedule()
    } catch {
      this.storageFailed()
    } finally {
      this.writes -= 1
      this.render()
    }
  }

  stopEvent(event) {
    event.preventDefault()
    event.stopPropagation()
  }

  restoreFailedValue({ action, target_id: target, payload }) {
    const rule = selectAction(this.manifest, action)
    if (rule?.projection !== "append" && rule?.projection !== "set") return
    const form = Array.from(this.el.querySelectorAll("form[data-adaptive-event]"))
      .find(el => el.dataset.adaptiveEvent === action && (el.dataset.adaptiveTarget || "default") === target)
    const control = form?.elements.namedItem(rule.input)
    if (control?.value === "") control.value = payload.value
  }

  storageFailed() {
    this.localError = "storage"
    this.render()
  }

  online() {
    return this.connected && navigator.onLine && !this.destroyed
  }

  mode() {
    if (!this.online()) return "offline"
    if (this.failures || this.unauthorized || this.budget?.mode === "degraded") return "degraded"
    if (this.budget?.mode === "recovery" || (this.recovering && pendingOf(this.snapshot))) {
      return "recovery"
    }
    return this.budget ? "normal" : "recovery"
  }

  transportChanged(connected) {
    this.connected = connected
    this.recovering = true
    this.budget = null
    this.retryAt = 0
    this.authRetryAt = 0
    this.failures = 0
    this.retryStreak = 0
    if (this.online()) this.notice = null
    if (!this.online()) {
      clearTimeout(this.timer)
      this.timer = null
      this.cancelRequest?.()
    } else {
      this.refresh()
    }
    this.render()
  }

  nextAttempt() {
    return Math.max(this.retryAt, this.unauthorized ? this.authRetryAt : 0)
  }

  schedule(delay = 0) {
    if (!this.ready || !this.online() || this.busy) return
    // An idle page needs no probe unless it has never received a budget.
    if (!pendingOf(this.snapshot) && !this.needState && (this.budget || this.failures || this.unauthorized)) return
    const at = Math.max(Date.now() + delay, this.nextAttempt())
    if (this.timer !== null && this.timer !== undefined && this.wakeAt <= at) return
    clearTimeout(this.timer)
    this.wakeAt = at
    this.timer = setTimeout(() => {
      this.timer = null
      this.flush()
    }, Math.max(0, at - Date.now()))
  }

  markUnauthorized() {
    this.unauthorized = true
    this.authRetryAt = Date.now() + jittered(authProbeDelay, authProbeDelay / 2)
  }

  acceptReply(reply, capacityRevision) {
    if (!reply || typeof reply !== "object") throw new Error("Adaptive reply missing")
    if (reply.error === "unauthorized") {
      this.markUnauthorized()
    } else if (reply.state && !reply.error) {
      // A reply carrying state means `context/1` succeeded again.
      this.unauthorized = false
    }
    if (capacityRevision === this.capacityRevision) this.acceptBudget(reply.budget)
    if (reply.error === "unavailable" || reply.error === "adaptive_disabled") {
      throw new Error(`Adaptive gateway ${reply.error}`)
    }
    if (!this.unauthorized && reply.state) {
      this.acceptState(reply.state)
      this.needState = false
    }
    this.failures = 0
  }

  canSync() {
    return this.budget && this.budget.mode !== "degraded" && this.budget.limit > 0
  }

  async flush() {
    if (!this.online() || this.busy) return
    if (Date.now() < this.nextAttempt()) return this.schedule()
    this.busy = true
    let lease
    try {
      if (this.unauthorized || !this.canSync() || this.needState) {
        const capacityRevision = this.capacityRevision
        this.acceptReply(await this.request("adaptive:budget", {}), capacityRevision)
      }
      if (this.unauthorized) return
      if (!this.canSync()) {
        this.retryAt = Math.max(this.retryAt, Date.now() + jittered(capacityProbeDelay, capacityProbeDelay / 2))
        return
      }
      if (!this.online() || Date.now() < this.retryAt) return
      if (!this.snapshot.records.length) {
        if (this.snapshot.events?.length) await this.replayEvents()
        return
      }
      const recovery = this.mode() === "recovery"
      lease = operationId()
      const claim = await this.claim(lease, this.budget.limit)
      if (!claim.length || !this.online()) return

      const claimed = new Set(claim.map(operation => operation.op_id))
      this.inFlight = new Set(claimed)
      this.render()
      const capacityRevision = this.capacityRevision
      // Any canonical state rendered after this reply includes its commits.
      const syncVersion = stateVersion(this.state)
      const reply = await this.request("adaptive:sync", {
        operations: claim,
        state: stateVersion(this.state) < 0 || this.needState
      })
      const results = new Map((reply?.results || []).filter(result => claimed.has(result.op_id))
        .map(result => [result.op_id, result]))
      for (const [id, result] of results) {
        if (result.reason === "unauthorized") {
          this.markUnauthorized()
          results.delete(id)
        }
      }
      this.acceptReply(reply, capacityRevision)
      const state = this.unauthorized ? undefined : reply.state
      if (await this.finish(lease, { results, state, claimed, syncVersion })) lease = null
      if (Array.from(results.values()).some(result => terminal.has(result.status))) {
        this.lastStatus = "confirmed"
      }
      const retrying = claim.some(({ op_id }) => !terminal.has(results.get(op_id)?.status))
      this.retryStreak = retrying ? this.retryStreak + 1 : 0
      const pacing = retrying ? backoff(300, this.retryStreak) : recovery ? 250 : 0
      this.retryAt = Math.max(this.retryAt, Date.now() + jittered(pacing))
    } catch {
      if (this.online()) {
        this.recovering = true
        this.budget = null
        this.failures += 1
        this.retryAt = Date.now() + jittered(backoff(500, this.failures), 250)
      }
    } finally {
      if (lease) {
        try {
          await this.finish(lease)
        } catch {
          // The lease expires if its release cannot be persisted.
        }
      }
      this.inFlight.clear()
      this.busy = false
      this.render()
      this.schedule()
    }
  }

  async claim(lease, limit) {
    const { snapshot, result } = await this.syncJournal(entry => {
      if (entry.lease?.expires > Date.now() || !entry.records.length) return
      entry.lease = { token: lease, expires: Date.now() + requestTimeout + 2_500 }
      return entry.records.slice(0, limit).map(record => {
        record.sent = true
        return record.operation
      })
    })
    this.acceptSnapshot(snapshot)
    if (result === undefined && snapshot.lease) this.retryAt = Date.now() + jittered(500, 250)
    return result || []
  }

  // `claimed` is set only when the server answered: those operations without a
  // terminal result were not applied, so they may be coalesced again.
  async finish(lease, { results = new Map(), state, claimed, syncVersion = -1 } = {}) {
    const committed = []
    const { snapshot, result } = await this.syncJournal(entry => {
      if (entry.lease?.token !== lease) return
      delete entry.lease
      // Only one page holds the lease, so this reply is the newest server state.
      if (stateVersion(state) >= 0) {
        entry.state = state
        entry.stateAt = Date.now()
      }
      entry.records = entry.records.filter(record => {
        const { operation } = record
        const outcome = results.get(operation.op_id)
        if (!terminal.has(outcome?.status)) {
          if (claimed?.has(operation.op_id)) record.sent = false
          return true
        }
        if (outcome.status !== "committed") {
          entry.failure = { operation, status: outcome.status, reason: outcome.reason }
        } else {
          committed.push(operation)
        }
        return false
      })
      return true
    })
    if (result && committed.length && stateVersion(this.state) <= syncVersion) {
      for (const operation of committed) {
        this.settled.push({ operation, settled: true, version: syncVersion, at: Date.now() })
      }
      setTimeout(() => this.checkSettled(), 3_100)
    }
    this.acceptSnapshot(snapshot, result)
    return result
  }

  async syncJournal(update) {
    try {
      const result = await journal(this.scope, update)
      if (result.result !== undefined) this.syncError = null
      return result
    } catch (error) {
      this.syncError = "sync_storage"
      throw error
    }
  }

  request(event, payload) {
    return new Promise((resolve, reject) => {
      const finish = (callback, value) => {
        if (this.cancelRequest !== cancel) return
        this.cancelRequest = null
        clearTimeout(timeout)
        callback(value)
      }
      const cancel = () => finish(reject, new Error("Adaptive request interrupted"))
      // The callback form of pushEvent drops push errors silently: the
      // timeout is what detects them.
      const timeout = setTimeout(cancel, requestTimeout)
      this.cancelRequest = cancel
      try {
        this.hook.pushEvent(event, payload, reply => finish(resolve, reply))
      } catch {
        cancel()
      }
    })
  }

  status() {
    const failure = this.snapshot.failure
    const error = this.localError || this.syncError || (this.unauthorized ? "unauthorized" : null)
    if (error) return { status: "error", reason: error, message: this.label(error) }
    if (failure) {
      const reason = failure.reason || failure.status
      return { status: "error", reason, message: this.label(reason) || this.label(failure.status) }
    }
    const status = this.writes ? "saving"
      : this.inFlight.size ? "sending"
        : pendingOf(this.snapshot) ? "saved" : this.lastStatus
    if (this.notice) return { status, reason: this.notice, message: this.label(this.notice) }
    const key = status === "saved" && memoryMode ? "saved_memory" : status
    return { status, reason: null, message: this.label(key) }
  }

  render() {
    if (this.destroyed) return
    const projection = project(this.state, [...this.settled, ...this.snapshot.records], this.manifest)
    const mode = this.mode()
    const { status, reason, message } = this.status()
    const failure = this.snapshot.failure

    this.el.dataset.adaptiveReady = String(Boolean(this.ready))
    this.el.dataset.mode = mode
    this.el.dataset.status = status
    this.el.dataset.storage = memoryMode ? "memory" : "indexeddb"
    this.el.dataset.pending = String(pendingOf(this.snapshot))
    this.renderIndicator(mode, status, reason, message)
    this.forElements("mode", el => {
      el.dataset.mode = mode
      this.setText(el, this.label(mode))
    })
    this.forElements("status", el => {
      el.dataset.status = status
      this.setReason(el, reason)
      this.setText(el, message)
    })
    this.forElements("pending", el => this.setText(el, pendingOf(this.snapshot)))
    this.forElements("text", (el, field) => this.setText(el, projection[field] ?? ""))
    this.forElements("toggle", (el, field) => el.setAttribute("aria-pressed", String(Boolean(projection[field]))))
    this.forElements("list", (el, field) => this.renderList(el, projection[field] || []))
    this.forElements("error", (el, field) => {
      const invalid = this.validation.get(field)
      const failureField = selectAction(this.manifest, failure?.operation.action)?.field
      if (invalid) {
        this.setReason(el, invalid.reason)
        this.setText(el, this.label(invalid.reason, invalid.params))
      } else if (field === failureField && status === "error") {
        this.setReason(el, reason)
        this.setText(el, message)
      } else {
        this.setReason(el, null)
        this.setText(el, "")
      }
    })
    this.forElements("server-only", el => {
      el.setAttribute("aria-disabled", String(!this.online()))
    })
  }

  // Pages without [data-adaptive-mode] or [data-adaptive-status] still tell
  // the user that their action is waiting: a small status element is added to
  // <body>, outside the LiveView container, so patches never remove it. Style
  // or hide it with `#adaptive-indicator` / `.adaptive-indicator`.
  renderIndicator(mode, status, reason, message) {
    const own = this.el.querySelector("[data-adaptive-mode],[data-adaptive-status]")
    const pending = pendingOf(this.snapshot)
    const show = !own && this.defer && (pending > 0 || mode !== "normal")
    if (!show) {
      this.indicator?.remove()
      this.indicator = null
      return
    }
    if (!this.indicator) {
      this.indicator = document.createElement("div")
      this.indicator.id = "adaptive-indicator"
      this.indicator.className = "adaptive-indicator"
      this.indicator.setAttribute("role", "status")
      this.indicator.setAttribute("aria-live", "polite")
      this.indicator.style.cssText = "position:fixed;right:1rem;bottom:1rem;z-index:2147483000;" +
        "padding:.5rem .75rem;border-radius:.5rem;background:#1f2937;color:#fff;font:14px/1.4 system-ui,sans-serif;" +
        "box-shadow:0 4px 12px rgba(0,0,0,.2)"
      document.body.appendChild(this.indicator)
    }
    this.indicator.dataset.mode = mode
    this.indicator.dataset.status = status
    this.indicator.dataset.pending = String(pending)
    const text = [this.label(mode), pending ? this.label("queued", { count: pending }) : message]
      .filter(Boolean).join(" · ")
    this.setText(this.indicator, text)
  }

  forElements(attribute, fn) {
    const name = `data-adaptive-${attribute}`
    for (const el of this.el.querySelectorAll(`[${name}]`)) {
      if (el.matches(ownedSelector) && el.getAttribute("phx-update") !== "ignore") el.setAttribute("phx-update", "ignore")
      fn(el, el.getAttribute(name))
    }
  }

  setReason(el, reason) {
    if (reason) {
      if (el.dataset.reason !== reason) el.dataset.reason = reason
    } else if (el.hasAttribute("data-reason")) {
      el.removeAttribute("data-reason")
    }
  }

  setText(el, value) {
    const text = String(value)
    if (el.textContent !== text) el.textContent = text
  }

  renderList(el, items) {
    const children = new Map()
    for (const li of Array.from(el.children)) {
      if (li.dataset.id) children.set(li.dataset.id, li)
      else li.remove()
    }
    let next = el.firstElementChild
    for (const { id, value, pending } of items) {
      const key = String(id)
      let li = children.get(key)
      if (!li) {
        li = document.createElement("li")
        li.dataset.id = key
      }
      children.delete(key)
      li.dataset.status = pending ? (this.inFlight.has(id) ? "sending" : "saved") : "confirmed"
      this.setText(li, value)
      if (li !== next) el.insertBefore(li, next)
      next = li.nextElementSibling
    }
    for (const li of children.values()) li.remove()
  }

  updated() {
    if (this.destroyed) return
    this.readAttributes()
    // Only a newer budget: re-accepting the current one would reset pacing.
    const budget = this.attribute("adaptiveBudget")
    if (this.budget && Number.isSafeInteger(budget?.revision) && budget.revision > (this.budget.revision ?? 0)) {
      this.acceptBudget(budget)
      this.schedule()
    }
    this.render()
  }

  destroy() {
    this.destroyed = true
    regions.delete(this)
    this.indicator?.remove()
    if (this.view?.adaptiveRegion === this) this.view.adaptiveRegion = null
    this.listeners.abort()
    clearTimeout(this.timer)
    this.cancelRequest?.()
    this.hook.removeHandleEvent(this.capacityRef)
    this.channel?.close()
    this.channel = null
  }
}

export const AdaptiveLiveView = {
  mounted() {
    this.adaptiveRegion = new AdaptiveRegion(this)
  },
  updated() {
    if (this.adaptiveRegion.scope !== this.el.dataset.adaptiveScope) {
      this.adaptiveRegion.destroy()
      this.adaptiveRegion = new AdaptiveRegion(this)
    } else {
      this.adaptiveRegion.updated()
    }
  },
  disconnected() {
    this.adaptiveRegion.transportChanged(false)
  },
  reconnected() {
    this.adaptiveRegion.transportChanged(true)
  },
  destroyed() {
    this.adaptiveRegion.destroy()
  }
}

/** @internal Exposed for unit tests; not part of the public API. */
export const __internals__ = { applyPatch, backoff, formatLabel, jittered, journal, project, stateVersion }
