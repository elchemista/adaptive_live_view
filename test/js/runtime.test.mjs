import { test } from "node:test"
import assert from "node:assert/strict"
import { __internals__ } from "../../priv/static/adaptive_live_view.js"

const { backoff, formatLabel, jittered, journal, project, stateVersion } = __internals__

test("formats labels with parameters and never invents text", () => {
  const labels = { too_long: "Use at most {max} characters.", odd: 42 }
  assert.equal(formatLabel(labels, "too_long", { max: 60 }), "Use at most 60 characters.")
  assert.equal(formatLabel(labels, "too_long"), "Use at most {max} characters.")
  assert.equal(formatLabel(labels, "missing"), "")
  assert.equal(formatLabel(labels, "odd"), "")
  assert.equal(formatLabel(labels, "toString"), "")
  assert.equal(formatLabel(null, "too_long"), "")
})

test("projects pending set, toggle and append operations over the canonical state", () => {
  const manifest = {
    save: { projection: "set", field: "profile" },
    like: { projection: "toggle", field: "liked" },
    send: { projection: "append", field: "messages" }
  }
  const state = { version: 3, profile: "Guest", liked: false, messages: [{ id: "a", value: "hi" }] }
  const records = [
    { operation: { op_id: "1", action: "save", payload: { value: "Ada" } } },
    { operation: { op_id: "2", action: "like", payload: { value: true } } },
    { operation: { op_id: "a", action: "send", payload: { value: "duplicate" } } },
    { operation: { op_id: "3", action: "send", payload: { value: "new" } } },
    { operation: { op_id: "4", action: "unknown", payload: { value: "x" } } }
  ]
  const projection = project(state, records, manifest)
  assert.equal(projection.profile, "Ada")
  assert.equal(projection.liked, true)
  assert.deepEqual(projection.messages, [
    { id: "a", value: "hi" },
    { id: "3", value: "new", pending: true }
  ])
  assert.equal(state.messages.length, 1, "the canonical state is not mutated")
  assert.equal(Object.getPrototypeOf(projection), null)
})

test("spreads retries without going below the server hint", () => {
  for (let i = 0; i < 200; i++) {
    const delay = jittered(1_000)
    assert.ok(delay >= 1_000 && delay <= 2_000)
    const resume = jittered(50, 1_500)
    assert.ok(resume >= 50 && resume <= 1_550)
  }
  assert.equal(jittered(0), 0)
  assert.equal(backoff(300, 1), 300)
  assert.equal(backoff(300, 3), 1_200)
  assert.equal(backoff(300, 50), 30_000)
})

test("reads only valid canonical versions", () => {
  assert.equal(stateVersion({ version: 4 }), 4)
  assert.equal(stateVersion({ version: -1 }), -1)
  assert.equal(stateVersion({ version: "4" }), -1)
  assert.equal(stateVersion(null), -1)
})

test("falls back to an in-memory journal when IndexedDB is unavailable", async () => {
  const before = Date.now()
  const created = await journal("scope-a", entry => {
    entry.records.push({ operation: { op_id: "1" } })
    return true
  })
  assert.ok(created.snapshot.revision > before, "a new journal starts above old revisions")
  assert.equal(created.result, true)

  const read = await journal("scope-a")
  assert.equal(read.snapshot.records.length, 1)
  assert.equal(read.snapshot.revision, created.snapshot.revision)
  read.snapshot.records.push("mutated")
  assert.equal((await journal("scope-a")).snapshot.records.length, 1, "reads are copies")

  await assert.rejects(journal("scope-a", entry => {
    entry.records = []
    throw new Error("abort")
  }))
  assert.equal((await journal("scope-a")).snapshot.records.length, 1, "a failed update stores nothing")
})

test("applies patches to a copy and refuses unknown or unsafe paths", () => {
  const { applyPatch } = __internals__
  const state = { version: 1, comments: [{ id: "a", value: "x" }] }
  const next = applyPatch(state, [
    { op: "replace", path: "/version", value: 2 },
    { op: "add", path: "/comments/-", value: { id: "b", value: "y" } },
    { op: "remove", path: "/comments/0" }
  ])
  assert.deepEqual(next, { version: 2, comments: [{ id: "b", value: "y" }] })
  assert.equal(state.comments.length, 1, "the input is not mutated")
  assert.throws(() => applyPatch(state, [{ op: "replace", path: "/missing/x", value: 1 }]))
  assert.throws(() => applyPatch(state, [{ op: "add", path: "/__proto__", value: {} }]))
  assert.throws(() => applyPatch(state, [{ op: "remove", path: "/comments/5" }]))
})

test("settled operations project as confirmed items", () => {
  const manifest = { send: { projection: "append", field: "messages" } }
  const projection = project({ version: 1, messages: [] }, [
    { operation: { op_id: "1", action: "send", payload: { value: "done" } }, settled: true },
    { operation: { op_id: "2", action: "send", payload: { value: "queued" } } }
  ], manifest)
  assert.deepEqual(projection.messages, [
    { id: "1", value: "done", pending: false },
    { id: "2", value: "queued", pending: true }
  ])
})
