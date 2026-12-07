const storeName = "journals"
const requestTimeout = 5_000
const capacityProbeDelay = 10_000
const terminal = new Set(["committed", "rejected", "conflict"])
let database

function openDatabase() {
  if (!database) {
    database = new Promise((resolve, reject) => {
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
        resolve(request.result)
      }
    }).catch(error => {
      database = undefined
      throw error
    })
  }
  return database
}

async function journal(scope, update) {
  const db = await openDatabase()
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
        snapshot = get.result || { scope, revision: 0, records: [] }
        result = update?.(snapshot)
        if (result !== undefined) {
          snapshot.revision += 1
          store.put(snapshot)
        }
      } catch (error) {
        updateError = error
        tx.abort()
      }
    }
  })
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

function project(state, records, manifest) {
  const projection = Object.assign(Object.create(null), state)
  const appendIds = new Map()
  for (const { operation } of records) {
    const action = selectAction(manifest, operation.action)
    if (!action) continue
    const { field } = action
    if (action.projection === "append") {
      if (!appendIds.has(field)) {
        projection[field] = [...(projection[field] || [])]
        appendIds.set(field, new Set(projection[field].flatMap(item => [item.id, item.op_id])))
      }
      if (!appendIds.get(field).has(operation.op_id)) {
        projection[field].push({ id: operation.op_id, value: operation.payload.value, pending: true })
      }
    } else if (action.projection === "set" || action.projection === "toggle") {
      projection[field] = operation.payload.value
    }
  }
  return projection
}

const modeLabels = {
  normal: "Online",
  degraded: "Degradato",
  offline: "Offline",
  recovery: "Ripristino"
}

const statusLabels = {
  ready: "",
  saving: "Salvataggio sul dispositivo…",
  saved: "Salvato sul dispositivo",
  sending: "In invio",
  confirmed: "Confermato",
  error: "Da correggere"
}

const failureLabels = {
  unauthorized: "Sessione scaduta. Accedi di nuovo per sincronizzare.",
  conflict: "Il valore sul server è cambiato. Controlla e riprova.",
  storage: "Impossibile salvare sul dispositivo.",
  sync_storage: "Impossibile aggiornare il registro locale. Verrà ritentato.",
  required: "Compila questo campo.",
  rejected: "Operazione rifiutata. Controlla il valore e riprova."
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
    this.validation = new Map()
    this.writes = 0
    this.failures = 0
    this.capacityRevision = 0
    this.retryAt = 0
    this.lastStatus = "ready"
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
      if (event.data === this.scope) this.refresh()
    })
    for (const type of ["click", "input", "change", "submit"]) {
      this.listen(this.el, type, event => {
        // A stopped adaptive submit never reaches Phoenix's delegated listener.
        this.handleInput(event).catch(() => this.storageFailed())
      }, true)
    }
    this.listen(window, "offline", () => this.transportChanged(this.connected))
    this.listen(window, "online", () => this.transportChanged(this.connected))
    this.listen(window, "focus", () => this.refresh())
    this.capacityRef = hook.handleEvent("adaptive:capacity", response => {
      if (this.authorized === false) return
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

  readAttributes() {
    this.manifest = readJSON(this.el.dataset.adaptiveManifest) || {}
    this.acceptState(readJSON(this.el.dataset.adaptiveState))
  }

  acceptState(state) {
    if (stateVersion(state) >= 0 && stateVersion(state) >= stateVersion(this.state)) {
      this.state = state
    }
  }

  acceptBudget(budget) {
    if (budget && Object.hasOwn(modeLabels, budget.mode) &&
      Number.isInteger(budget.limit) && budget.limit >= 0) {
      if (Number.isSafeInteger(budget.revision) && budget.revision < (this.budget?.revision ?? 0)) return
      const resumed = this.budget?.mode === "degraded" && budget.mode !== "degraded"
      this.budget = budget
      const delay = Math.max(0, budget.retry_after_ms || 0, resumed ? 50 : 0)
      this.retryAt = Date.now() + delay + (delay ? Math.random() * 150 : 0)
      if (budget.mode === "degraded") {
        this.recovering = true
        this.retryAt = Math.max(this.retryAt, Date.now() + capacityProbeDelay + Math.random() * 1_000)
      }
    }
  }

  async refresh() {
    try {
      if (!this.scope) throw new Error("Adaptive scope required")
      const { snapshot } = await journal(this.scope)
      if (!this.ready && snapshot.records.length) this.recovering = true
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
    if (this.snapshot.records.length && !snapshot.records.length) {
      this.lastStatus = "confirmed"
      if (this.budget?.mode === "normal") this.recovering = false
    }
    this.snapshot = snapshot
    this.acceptState(snapshot.state)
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
      if (!this.online()) this.stopEvent(event)
      return
    }
    if (!rule || ((event.type === "input" || event.type === "change") && rule.mode !== "local_only") ||
      (event.type === "click" && rule.projection === "required")) return

    if (rule.mode !== "deferred" && rule.mode !== "local_only") return
    this.stopEvent(event)
    const form = el instanceof HTMLFormElement ? el : null
    const control = form?.elements.namedItem(rule.input) || el
    const initial = control.value
    const value = rule.projection === "toggle" ? false : typeof initial === "string" ? initial.trim() : ""
    const invalid = typeof value === "string" && (!value || Array.from(value).length > (rule.max_length || Infinity))
    if (invalid) {
      const reason = value ? `Usa al massimo ${rule.max_length} caratteri.` : failureLabels.required
      this.validation.set(rule.field, reason)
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
          operation.payload.value = !project(base, entry.records, this.manifest)[rule.field]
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
    this.localError = failureLabels.storage
    this.render()
  }

  online() {
    return this.connected && navigator.onLine && !this.destroyed
  }

  mode() {
    if (!this.online()) return "offline"
    if (this.failures || this.authorized === false || this.budget?.mode === "degraded") return "degraded"
    if (this.budget?.mode === "recovery" || (this.recovering && this.snapshot.records.length)) {
      return "recovery"
    }
    return this.budget ? "normal" : "recovery"
  }

  transportChanged(connected) {
    this.connected = connected
    this.recovering = true
    this.budget = null
    this.retryAt = 0
    this.failures = 0
    if (!this.online()) {
      clearTimeout(this.timer)
      this.timer = null
      this.cancelRequest?.()
    } else {
      this.refresh()
    }
    this.render()
  }

  schedule(delay = 0) {
    if (!this.ready || !this.online() || this.authorized === false || this.busy) return
    if ((this.budget || this.failures) && !this.snapshot.records.length) return
    const at = Math.max(Date.now() + delay, this.retryAt)
    if (this.timer !== null && this.timer !== undefined && this.wakeAt <= at) return
    clearTimeout(this.timer)
    this.wakeAt = at
    this.timer = setTimeout(() => {
      this.timer = null
      this.flush()
    }, Math.max(0, at - Date.now()))
  }

  async flush() {
    if (!this.online() || this.busy) return
    if (Date.now() < this.retryAt) return this.schedule()
    this.busy = true
    let lease
    try {
      if (!this.budget || this.budget.mode === "degraded" || !this.budget.limit) {
        const capacityRevision = this.capacityRevision
        const reply = await this.request("adaptive:budget", {})
        this.acceptState(reply.state)
        if (capacityRevision === this.capacityRevision) this.acceptBudget(reply.budget)
        this.failures = 0
        if (reply.error === "unauthorized") this.authorized = false
      }
      if (!this.budget || this.budget.mode === "degraded" || !this.budget.limit) {
        this.retryAt = Date.now() + capacityProbeDelay + Math.random() * 1_000
        return
      }
      if (!this.online() || this.authorized === false || !this.snapshot.records.length) return
      if (Date.now() < this.retryAt) return
      const recovery = this.mode() === "recovery"
      lease = operationId()
      const claim = await this.claim(lease, Math.min(this.budget.limit, recovery ? 2 : 8))
      if (!claim.length || !this.online()) return

      this.inFlight = new Set(claim.map(operation => operation.op_id))
      this.render()
      const capacityRevision = this.capacityRevision
      const reply = await this.request("adaptive:sync", { operations: claim })
      const results = new Map((reply.results || []).filter(result => this.inFlight.has(result.op_id))
        .map(result => [result.op_id, result]))
      if (reply.error === "unauthorized") this.authorized = false
      for (const [id, result] of results) {
        if (result.reason === "unauthorized" || result.reason === "session_expired") {
          this.authorized = false
          results.delete(id)
        }
      }
      const state = this.authorized === false ? undefined : reply.state
      this.acceptState(state)
      if (capacityRevision === this.capacityRevision) this.acceptBudget(reply.budget)
      this.failures = 0
      if (await this.finish(lease, results, state)) lease = null
      if (Array.from(results.values()).some(result => terminal.has(result.status))) {
        this.lastStatus = "confirmed"
      }
      const retrying = claim.some(({ op_id }) => !terminal.has(results.get(op_id)?.status))
      const pacing = retrying ? 300 : recovery ? 250 : 0
      this.retryAt = Math.max(this.retryAt, Date.now() + pacing + (pacing > 0 ? Math.random() * 100 : 0))
    } catch {
      if (this.online()) {
        this.recovering = true
        this.budget = null
        this.failures += 1
        this.retryAt = Date.now() + Math.min(10_000, 250 * 2 ** this.failures) + Math.random() * 250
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
    if (result === undefined && snapshot.lease) this.retryAt = Date.now() + 500 + Math.random() * 250
    return result || []
  }

  async finish(lease, results = new Map(), state) {
    const { snapshot, result } = await this.syncJournal(entry => {
      if (entry.lease?.token !== lease) return
      delete entry.lease
      if (stateVersion(state) >= 0 && stateVersion(state) >= stateVersion(entry.state)) entry.state = state
      entry.records = entry.records.filter(({ operation }) => {
        const outcome = results.get(operation.op_id)
        if (!terminal.has(outcome?.status)) return true
        if (outcome.status !== "committed") {
          entry.failure = { operation, status: outcome.status, reason: outcome.reason }
        }
        return false
      })
      return true
    })
    this.acceptSnapshot(snapshot, result)
    return result
  }

  async syncJournal(update) {
    try {
      const result = await journal(this.scope, update)
      if (result.result !== undefined) this.syncError = null
      return result
    } catch (error) {
      this.syncError = failureLabels.sync_storage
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
      const timeout = setTimeout(cancel, requestTimeout)
      this.cancelRequest = cancel
      try {
        if (this.hook.pushEvent(event, payload, reply => finish(resolve, reply)) === false) cancel()
      } catch {
        cancel()
      }
    })
  }

  render() {
    if (this.destroyed) return
    const projection = project(this.state, this.snapshot.records, this.manifest)
    const mode = this.mode()
    const failure = this.snapshot.failure
    const error = this.localError || this.syncError ||
      (this.authorized === false ? failureLabels.unauthorized : null)
    const status = error || failure ? "error"
      : this.writes ? "saving"
        : this.inFlight.size ? "sending"
          : this.snapshot.records.length ? "saved" : this.lastStatus
    const message = error || (failure && (Object.hasOwn(failureLabels, failure.reason)
      ? failureLabels[failure.reason] : failureLabels[failure.status]))
      || statusLabels[status]

    this.el.dataset.adaptiveReady = String(Boolean(this.ready))
    this.forElements("mode", el => {
      el.dataset.mode = mode
      this.setText(el, modeLabels[mode])
    })
    this.forElements("status", el => {
      el.dataset.status = status
      this.setText(el, message)
    })
    this.forElements("pending", el => this.setText(el, this.snapshot.records.length))
    this.forElements("text", (el, field) => this.setText(el, projection[field] ?? ""))
    this.forElements("toggle", (el, field) => el.setAttribute("aria-pressed", String(Boolean(projection[field]))))
    this.forElements("list", (el, field) => this.renderList(el, projection[field] || []))
    this.forElements("error", (el, field) => {
      const failureField = selectAction(this.manifest, failure?.operation.action)?.field
      this.setText(el, this.validation.get(field) || (field === failureField ? message : ""))
    })
    this.forElements("server-only", el => {
      el.setAttribute("aria-disabled", String(!this.online()))
    })
  }

  forElements(attribute, fn) {
    const name = `data-adaptive-${attribute}`
    for (const el of this.el.querySelectorAll(`[${name}]`)) fn(el, el.getAttribute(name))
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

  destroy() {
    this.destroyed = true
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
      this.adaptiveRegion.readAttributes()
      this.adaptiveRegion.render()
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
