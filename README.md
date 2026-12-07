# Adaptive LiveView

Adaptive LiveView keeps Phoenix LiveView pages usable when the node is overloaded
or the connection drops. While the server is under pressure, user actions are kept
in the browser (IndexedDB) instead of hitting the server, and they are delivered
in paced batches once capacity returns. When the node is healthy, pages behave
exactly like ordinary LiveView.

It has two modes, which can be combined on the same page:

- **Deferred events (zero code).** Add `use AdaptiveLiveView` to a LiveView and
  nothing else. While the node is degraded or the page is offline, ordinary
  `phx-submit` and `phx-click` events are queued in the browser and later replayed,
  once, to your existing `handle_event/3`. The user sees that the action is queued;
  the result appears when the server processes it.
- **Declared events (optimistic results).** Declare an event as deferrable and say
  how it changes the page (`:set`, `:toggle`, `:append`). The user sees the result
  immediately, the browser keeps it across reloads, and an adapter applies it on
  the server with deduplication.

A [Phoenix demo with SQLite](examples/adaptive_demo/README.md) shows both, next to
a native LiveView route for comparison.

## Contents

- [Quick start: zero-code mode](#quick-start-zero-code-mode)
- [Declared events](#declared-events)
- [Choosing a mode](#choosing-a-mode)
- [Options](#options)
- [Capacity signal (governor)](#capacity-signal-governor)
- [Labels, styling and the status indicator](#labels-styling-and-the-status-indicator)
- [Wire protocol and cost](#wire-protocol-and-cost)
- [Risks and limitations](#risks-and-limitations)
- [Benchmarks](#benchmarks)
- [Telemetry](#telemetry)
- [Development](#development)

## Quick start: zero-code mode

1. Add the dependency:

   ```elixir
   {:adaptive_live_view, path: "../adaptive_live_view"}
   ```

2. Register the hook in `assets/js/app.js`:

   ```js
   // Hex dependency (NODE_PATH includes deps, as for phoenix_live_view):
   import { AdaptiveLiveView } from "adaptive_live_view"
   // path: dependency (add Path.join(Mix.Project.build_path(), "lib") to esbuild's NODE_PATH):
   import { AdaptiveLiveView } from "adaptive_live_view/priv/static/adaptive_live_view.js"

   const liveSocket = new LiveSocket("/live", Socket, {
     hooks: { ...colocatedHooks, AdaptiveLiveView },
     // ...
   })
   ```

   With a `path:` dependency the short name does not resolve: `_build` holds only the
   dependency's `ebin` and `priv`, not its `package.json`.

3. Add one line to the LiveView, after `use Phoenix.LiveView` (or `use MyAppWeb, :live_view`):

   ```elixir
   defmodule MyAppWeb.PostLive do
     use MyAppWeb, :live_view
     use AdaptiveLiveView

     # mount/3, handle_event/3, render/1 or the .html.heex template: unchanged
   end
   ```

That is all. What happens then:

| Node / connection | `phx-submit`, `phx-click` |
|---|---|
| Normal | Sent to the server as usual. No journal, no extra cost. |
| Degraded, offline, or events already waiting | Stored in IndexedDB with an operation ID. LiveView receives an immediate acknowledgement, so forms and buttons are not locked. A small indicator says how many actions are waiting. |
| Recovery | Replayed in order, at the pace the governor allows, to your `handle_event/3`. Each event runs once, even if the browser has to resend it. |

`use AdaptiveLiveView` wraps the view's `render/1` (inline or a colocated template)
in an element carrying the hook. LiveView keeps patching the whole page as usual.

Exclude events that must reach the server immediately (navigation helpers,
admin controls, anything that only makes sense "now"):

```elixir
use AdaptiveLiveView, except: ["search", "open_modal"]
# or opt in event by event:
use AdaptiveLiveView, defer: ["create_post", "like"]
```

Read [Risks and limitations](#risks-and-limitations) before enabling it on a page.

## Declared events

Deferred native events cannot show their result before the server runs them,
because the result is computed by your `handle_event/3` and `render/1` on the
server. For actions where the user should see the result immediately (a post, a
comment, a like, a profile field), declare how the event changes the page:

```elixir
use AdaptiveLiveView,
  adapter: MyAppWeb.PostAdapter,
  state: :feed,
  labels: :adaptive_labels,
  pause_refresh: [:posts_changed]

adaptive_event "create_post",
  mode: :deferred, projection: :append, field: :posts, input: :body, max_length: 1_000

adaptive_event "rename",
  mode: :deferred, projection: :set, field: :title, max_length: 80, coalesce: :latest

adaptive_event "follow",
  mode: :deferred, projection: :toggle, field: :following, coalesce: :latest

def adaptive_labels do
  %{"degraded" => gettext("Limited"), "too_long" => gettext("Use at most {max} characters.")}
end
```

```heex
<span data-adaptive-mode></span>
<span data-adaptive-status aria-live="polite"></span>

<h1 data-adaptive-text="title">{@feed.title}</h1>
<form data-adaptive-event="rename">
  <input name="title" />
  <button type="submit" disabled data-adaptive-until-mounted>Rename</button>
</form>

<button data-adaptive-event="follow" data-adaptive-toggle="following"
        aria-pressed={to_string(@feed.following)}>Follow</button>

<ul data-adaptive-list="posts">
  <li :for={post <- @feed.posts} data-id={post.id}>{post.body}</li>
</ul>
<form data-adaptive-event="create_post">
  <textarea name="body"></textarea>
  <button type="submit" disabled data-adaptive-until-mounted>Publish</button>
</form>
<p data-adaptive-error="posts"></p>
```

`state: :feed` names the assign holding the **canonical projection**: a JSON
compatible map with an integer `version` that increases on every change. The
LiveView keeps it up to date as usual (for example by re-reading it on a PubSub
notification).

| Option of `adaptive_event` | Meaning |
|---|---|
| `mode:` | `:deferred` (kept in the browser, applied later), `:local_only` (validated in the browser only, with `projection: :required`), `:server_only` (always the normal LiveView path). |
| `projection:` | How the pending operation changes `field`: `:set` replaces the value, `:toggle` flips a boolean, `:append` adds an item to a list. |
| `field:` | The key of the canonical state the event changes, and the name used by `data-adaptive-text`, `data-adaptive-toggle`, `data-adaptive-list` and `data-adaptive-error`. |
| `input:` | The `name` of the form control the value comes from. Defaults to `field`. |
| `max_length:` | Maximum length, checked in the browser and again on the server (default 1024). |
| `coalesce:` | For `:set` and `:toggle`: pending operations with the same key are merged, so only the latest value is sent. |

| Markup | Rendered by the runtime |
|---|---|
| `data-adaptive-event="name"` | On a `<form>` (submit) or button (click): the declared event. |
| `data-adaptive-target="id"` | Optional target ID sent with the operation (default `"default"`). |
| `data-adaptive-text="field"` | Text content of `field`. |
| `data-adaptive-toggle="field"` | `aria-pressed` from a boolean `field`. |
| `data-adaptive-list="field"` | `<li data-id>` items of a list `field`; pending items carry `data-status="saved"` or `"sending"`, confirmed ones `"confirmed"`. |
| `data-adaptive-error="field"` | Validation or rejection message for `field`. |
| `data-adaptive-mode`, `data-adaptive-status`, `data-adaptive-pending` | Mode, status and number of waiting operations. |
| `data-adaptive-until-mounted` | Enabled once the runtime is ready. |

In an `:append` list, the canonical item created by the sender's own operation
must use the operation ID as its `id`, so the pending item and the canonical one
are recognised as the same.

### The adapter

```elixir
defmodule MyAppWeb.PostAdapter do
  @behaviour AdaptiveLiveView.Adapter

  @impl true
  def context(socket), do: {:ok, socket.assigns.current_user}   # or {:error, reason}

  @impl true
  def state(user), do: {:ok, Feed.projection(user)}

  @impl true
  def apply(user, %{op_id: op_id, action: "create_post", payload: %{"value" => body}}) do
    Feed.create_post(user, body, op_id)  # returns {:committed | :rejected | :conflict | :retry, reason}
  end
end
```

The adapter derives the actor from the authenticated socket, re-checks
authorization for every operation, and must apply each `op_id` at most once per
actor (store the outcome with the mutation in the same transaction, or use a
unique `op_id` column). `:retry` means the same envelope can be replayed safely.
An exception in `apply/2` is logged and counted as `:retry`; an unexpected return
value rejects the operation with `"invalid_adapter_result"`. If `context/1` fails,
or `apply/2` returns `{:rejected, "unauthorized"}`, the browser keeps the
operations and probes again after 30 seconds, on focus and on reconnection.

## Choosing a mode

| | Zero-code (deferred native events) | Declared events |
|---|---|---|
| LiveView code to change | One line | Declarations, markup attributes, an adapter |
| Feedback while degraded | "Queued" indicator; the result appears after the replay | The result, immediately |
| Survives reload / offline | Yes (queue in IndexedDB) | Yes (journal in IndexedDB) |
| Server entry point | Your `handle_event/3` | The adapter |
| Good for | Existing pages, submissions where "sent later" is acceptable | Posts, comments, likes, settings where users expect to see their change |
| Avoid for | Actions whose meaning depends on the moment (search, pagination, navigation, "accept this offer"), payments, permissions | Multi-field forms (one text value per event today) |

Both can run on the same LiveView: declared events are handled by the adapter,
every other `phx-submit`/`phx-click` follows the zero-code rules.

Leave server-only: payments, permissions, credentials, and anything that needs
an authoritative answer before the user continues.

## Options

```elixir
use AdaptiveLiveView,
  adapter: MyAdapter,          # required by declared :deferred events
  state: :canonical,           # assign with the canonical projection (declared events)
  defer: :all,                 # :all (default), a list of event names, or false
  except: [],                  # native events never deferred
  only: :all,                  # or a list of live_actions where the page is adaptive
  pause_refresh: [],           # invalidation messages held while degraded
  labels: %{},                 # a map, or the name of a function/0 of the view
  scope: nil,                  # name of a function(params, session) returning the journal scope
  root: true                   # false: place <.adaptive_region> yourself (declared events only)
```

- **`only:`** is checked on every event, so `push_patch` between actions is handled.
  Outside the listed actions there is no adaptive root and no interception.
- **`pause_refresh:`** takes message tags: `:post_changed` matches `:post_changed`
  and `{:post_changed, ...}`. While degraded the messages are held and
  deduplicated, and once capacity returns they are replayed within the
  governor's `refresh` limit, so views do not all re-read at the same instant. The
  `handle_info/2` for them must re-read current state.
- **`scope:`** keys the browser journal. The default is a hash of the view, the
  route parameters and the session's CSRF token, which Phoenix renews on login
  and logout, so identities never share a journal. Only the hash reaches the
  browser. Name your own function if your app changes identity without renewing
  the session.
- **`AdaptiveLiveView.mode(socket)`** returns `:normal`, `:recovery` or `:degraded`,
  to govern other work in application code.

## Capacity signal (governor)

```elixir
# config/runtime.exs
config :adaptive_live_view, AdaptiveLiveView.Governor,
  scheduler: [high: 0.90, low: 0.65],
  interval_ms: 500,
  enter_ms: 1_000,
  stable_ms: 4_000,
  recovery_ms: 4_000,
  normal: [batch: 8, work: 96, concurrent: 16, refresh: 1_000],
  recovery: [batch: 2, work: 12, concurrent: 3, refresh: 100]
```

With this configuration the node enters **Degraded** after one second at or above
90% scheduler utilization, moves to **Recovery** after four seconds below 65%,
and to **Normal** after four more. Each transition is published once over
PubSub, and connected adaptive LiveViews receive it on their socket. Unknown
configuration keys raise at startup.

`batch` (up to 16), `work`, `concurrent` and `refresh` are the batch size, the
work admitted per one-second window, the concurrent gateway calls and the
replayed refresh notifications per second on this node. Budget and admission
are read from an ETS table without messaging the governor process, so mounts and
syncs do not queue behind its mailbox when the node is busy.

Other resources report a normalized ratio, typically from a telemetry handler:

```elixir
{:ok, _budget} =
  AdaptiveLiveView.Governor.report_pressure(:db_pool, queue_time_ms / 100, ttl_ms: 1_000)

AdaptiveLiveView.Governor.diagnostics()
AdaptiveLiveView.Governor.set_mode(:degraded)   # manual override; :auto to return
```

A report above its high threshold can start Degraded; leaving requires every
available signal below its low threshold. Reports expire after their TTL and
values outside 0–1 are clamped. In the benchmark app, a monitor reporting the
worst Ecto pool queue time every 250 ms was enough to detect pool saturation.

## Labels, styling and the status indicator

The browser runtime contains no user-facing text. It exposes state as attributes
that CSS can turn into icons, and takes text from `labels:`:

- on the root: `data-mode` (`normal`, `degraded`, `recovery`, `offline`),
  `data-status` (`ready`, `saving`, `saved`, `sending`, `confirmed`, `error`),
  `data-storage` (`indexeddb`, `memory`) and `data-pending`;
- `data-mode` on `[data-adaptive-mode]`, `data-status` and `data-reason` on
  `[data-adaptive-status]`, `data-reason` on `[data-adaptive-error]`.

`labels:` is merged over `AdaptiveLiveView.Components.default_labels/0` (English).
Keys are mode, status and reason codes, including reasons returned by your
adapter. Parameters use `{name}` placeholders, not `%{name}`, so strings can go
through Gettext unchanged. `labels: false` renders no text.

Pages with no `[data-adaptive-mode]` or `[data-adaptive-status]` element (the
zero-code case) get a small status element, `#adaptive-indicator`, appended to
`<body>` outside the LiveView container while actions are waiting or the node is
not Normal. Style or hide it with `#adaptive-indicator` / `.adaptive-indicator`.

`element.adaptiveState` on the root returns the current canonical state; the
`data-adaptive-state` attribute holds the first render's copy only.

## Wire protocol and cost

- The canonical state is sent once, with the first render (and after a
  reconnection). Afterwards each change sends an RFC 6902 JSON Patch computed
  from the previous rendered value (LiveView keeps it in `__changed__`), with
  `from` and `to` versions, in `data-adaptive-patch`. Lists of items with an
  `id` produce minimal operations, including sliding windows (items appended at
  the end and dropped from the front). If a patch does not match the browser's
  version, the browser asks for the full state. This follows LiveVue's props
  diffing and LiveState's versioned patches.
- The sync reply carries no state: the page receives the canonical change
  through its own re-render. Committed operations stay on screen until the
  version that contains them arrives, so the old value never flashes.
- Elements rendered by the runtime are marked `phx-update="ignore"` in the
  browser, so morphdom skips them; the runtime keeps its own attributes across
  patches through LiveView's `onBeforeElUpdated` and `onPatchEnd` callbacks.
- The runtime is about 16 KB minified, 5.6 KB gzipped. In zero-code mode nothing
  is journaled while the node is Normal.

## Risks and limitations

Read this before enabling the library on a page.

### Zero-code mode (deferred native events)

- **The user does not see the result until the server runs the event.** The
  browser has neither your `handle_event/3` nor your `render/1`. It shows that the
  action is queued, not what it did. LiveView `JS` commands (`JS.add_class`,
  `JS.toggle_class`, `JS.hide`) still run immediately and can provide optimistic
  feedback, for example `phx-click={JS.push("like") |> JS.toggle_class("liked")}`.
- **Replays run later, against the state of that moment.** The event is processed
  as if the user had clicked when the server came back. This fits submissions
  ("create this post", "save this form", "like") and does not fit actions whose
  meaning depends on what the user saw (a price, a stock level, "accept this
  offer", a confirmation dialog). Put those in `except:`, or use `defer:` as an
  allow list.
- **Forms are not cleared.** The acknowledgement is local, so a form keeps its
  values until the replay re-renders it. Users may submit twice; the two
  submissions are two events.
- **Delivery is once per operation, with two exceptions.** Each queued event
  carries an operation ID (the `_adaptive_op` parameter, which your
  `handle_event/3` receives as an extra key; map patterns ignore it). The server
  records it before running the event and marks it done after the result is
  rendered. A resend after a lost acknowledgement is answered as a duplicate.
  If the LiveView process crashes before rendering, the event runs again on the
  next attempt: if the crash happened *after* your side effect (for example a
  database insert followed by an exception in `render`), the effect happens
  twice. Likewise, an event that ends with `push_navigate`/`redirect` (no render)
  is not marked done and can run again if its acknowledgement is lost.
  Deduplication entries live in ETS on the node for 24 hours: with several
  nodes, a resend that reaches another node is not recognised.
- **Not deferred:** `phx-change` (validation while typing), key events, focus and
  blur, uploads, events targeted at LiveComponents (their `cid` can change after a
  reconnection) and `pushEvent` from hooks. These follow the normal LiveView path,
  and fail as usual while offline.
- **Order is preserved per page scope**, not across pages or users. A replay can
  interleave with events of other users that happened meanwhile.
- **Every page with `use AdaptiveLiveView` defers by default.** Controls that must
  reach the server even while it is degraded (the demo's capacity buttons, admin
  actions) must be listed in `except:`.
- **It relies on LiveView internals.** The runtime wraps `View.pushWithReply`,
  reached through the hook's `__view()`. These are not public APIs: a LiveView
  release can change them. Pin `phoenix_live_view` and run the browser tests when
  upgrading; if the internals are missing, the root gets
  `data-adaptive-defer-unsupported="true"` and events go through normally.

### Declared events

- **One text value per event.** The payload is `%{"value" => string}` (or a
  boolean for `:toggle`). Multi-field forms, numbers, selects and attachments are
  not supported yet; one event per field works but is clumsy.
- **`:append` adds at the end.** A newest-first feed would show a pending item at
  the bottom.
- **One value per field.** `:set` and `:toggle` work on a single key of the
  state. Per-row actions in a list (a "done" toggle on each task) are not
  supported.
- **No server-generated data before confirmation:** no final ID, URL, timestamp
  or moderation result until the operation is committed.
- **The LiveView must refresh its canonical state** after a change (for example
  on PubSub), because the sync reply no longer carries it. Without that, the
  browser fetches the full state after three seconds.

### General

- **Eventual consistency.** While degraded, changes reach the server and other
  users only after recovery. In the benchmark, queued actions were persisted
  15–20 seconds after they were made, 8–14 seconds after the pressure ended
  (recovery hysteresis and paced replay included). The UI must make "waiting" visible.
- **Data on the device.** Queued actions and the canonical state are stored in
  IndexedDB, unencrypted, keyed by scope. Idle journals without pending work are
  deleted after seven days. Call `clearJournals()` (exported by the JS module) on
  logout; `clearJournals({ except: [scope] })` keeps the given scopes.
- **Queued work can be lost** if the user clears browser data, switches device, or
  if IndexedDB is unavailable (private browsing): the journal then lives in memory
  (`data-storage="memory"`) and does not survive a reload.
- **Offline works after the page is loaded.** A reload or a new navigation needs
  the network.
- **Capacity is per node** and only concerns LiveViews that use the library.
  LiveView processes and connections stay up while degraded.
- **CPU pressure gains little.** The BEAM schedules fairly; in the benchmark,
  CPU saturation hurt native pages only at extreme levels, and degrading did not
  free measurable capacity for the rest of the node. The clear benefit is under
  database or backend saturation and on unreliable networks.

## Benchmarks

Measured on a fresh `mix phx.new` application (Postgres, production build) with
a shared document page in three variants: native LiveView, declared events, and
the same native page plus `use AdaptiveLiveView` (zero-code). Twelve isolated
Chromium sessions act on the same document for 20-second windows (40% rename,
40% comment, 20% follow, 150–400 ms think time). The server runs on 4 dedicated
cores (`+S 4:4`), the browsers on others; results are averaged over two rounds
with alternating order.

| Scenario | Variant | Actions / user / min | Timeouts | LiveView crashes | Feedback p50 / p95 | Comment persisted p50 | KB / action | LiveView Mreductions |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| Normal | native | 202 | 0 | 0 | 13.6 / 23.1 ms | 15 ms | 12.3 | 134 |
| | declared events | 207 | 0 | 0 | 4.9 / 16.6 ms | 24 ms | 17.7 | 160 |
| | zero-code | 196 | 0.5 | 0 | 14.5 / 24.1 ms | 16 ms | 12.5 | 132 |
| CPU, 16 busy processes | native | 187 | 1 | 0 | 15.9 / 28.1 ms | 18 ms | 11.9 | 122 |
| | declared events | 205 | 0 | 0 | 9.2 / 12.0 ms | 15.8 s | 12.8 | 87 |
| | zero-code | 208 | 0 | 0 | 7.0 / 9.7 ms (queued) | 18.9 s | 12.0 | 138 |
| CPU, 128 busy processes | native | **61** | 9.5 | 0 | 42.6 / 60.1 ms | 45 ms | 9.9 | 56 |
| | declared events | 208 | 0 | 0 | 9.4 / 12.2 ms | 16.0 s | 11.9 | 84 |
| | zero-code | 208 | 0 | 0 | 7.2 / 9.8 ms (queued) | 19.7 s | 11.9 | 137 |
| Ecto pool saturated | native | **3** | 23.5 | **18.5** | 1,027 / 1,556 ms | 1.0 s, 9 lost | 27.6 | 0.3 |
| | declared events | 209 | 0 | 0 | 8.6 / 11.1 ms | 15.0 s | 10.9 | 79 |
| | zero-code | 209 | 0 | 0 | 6.8 / 8.6 ms (queued) | 18.7 s | 12.9 | 142 |

What the numbers say:

- **Zero-code mode costs nothing while the node is Normal**: same latency, bytes,
  reductions and writes as the native page, because events go straight through.
- **Under database saturation both adaptive variants keep the page usable**
  (about 209 actions per user per minute, no timeouts, no crashes, nothing lost)
  while the native page drops to 3 actions per minute, with crashes and lost
  submissions.
- **The work is moved, not removed.** Zero-code replays run every event through
  `handle_event/3`, so the total server work matches the native page. Declared
  events do less work (coalescing, paused refreshes, no state in replies) but
  cost about 40% more bytes and 20% more LiveView reductions than native while
  Normal, plus the adapter's deduplication writes.
- **CPU saturation barely hurts native pages until it is extreme** (128 busy
  processes on 4 schedulers), and degrading frees no measurable capacity for the
  rest of the node (the "other CPU work" column of the raw results stays within
  noise).

How to read it:

- *Feedback* is the time from the click to the page changing. For the zero-code
  page while degraded, the change is the "queued" acknowledgement, not the result.
- *Persisted* is the time until a comment is stored and shown as confirmed.
- *Native* pages under DB saturation crashed (`DBConnection` errors in
  `handle_event`), timed out and lost submissions; in a dedicated run the declared
  variant persisted 336 of 336 comments without duplicates.

The scripts are in the benchmark app (`browser/bench.mjs`); the demo has its own
[browser tests](examples/adaptive_demo/browser/README.md) and
[BEAM profiler](examples/adaptive_demo/bench/README.md).

## Telemetry

- `[:adaptive_live_view, :governor, :sample]` and `[:adaptive_live_view, :governor, :transition]`
- `[:adaptive_live_view, :sync, :stop]` — declared-event batches
- `[:adaptive_live_view, :refresh, :paused]`

## Development

```sh
mix deps.get
mix test                         # includes a patch round trip through the JS runtime (needs node)
node --test test/js/*.test.mjs
cd examples/adaptive_demo
mix test
```
