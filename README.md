# Adaptive LiveView

Adaptive LiveView sospende le sincronizzazioni e gli aggiornamenti non essenziali quando il nodo è sotto pressione. Le pagine aperte continuano ad accettare le azioni dichiarate come differibili, salvandole in IndexedDB. Il server riprende a riceverle in batch quando torna disponibile capacità. La [demo Phoenix con SQLite](examples/adaptive_demo/README.md) include profilo, like, chat e una route LiveView nativa per il confronto.

## Prova il cambio automatico

```sh
cd examples/adaptive_demo
mix setup
mix phx.server
```

Apri [localhost:4000](http://localhost:4000) in due schede. Premi **Simulate 95% load** in una scheda. Entrambe mostrano **Degradato** senza reload. Modifica il profilo o invia un messaggio mentre il carico simulato è alto. **Clear simulated load** fa passare le schede in Recovery e poi in Normal. La route `/baseline` usa le normali binding Phoenix, lo stesso dominio SQLite e un bundle JavaScript privo del runtime adaptive.

Per misurare la pressione effettiva degli scheduler BEAM avvia la demo con `ADAPTIVE_DEMO_SCHEDULER=true mix phx.server`. I pulsanti della demo servono per riprodurre le transizioni in sviluppo e test.

## Installazione nella tua app

1. Aggiungi al tuo `mix.exs` la dipendenza `{:adaptive_live_view, path: "../adaptive_live_view"}`, adattando il percorso alla tua directory.
2. Importa `{ AdaptiveLiveView }` da `adaptive_live_view/priv/static/adaptive_live_view.js` e registralo negli `hooks` di `LiveSocket`. Con esbuild, aggiungi `Path.join(Mix.Project.build_path(), "lib")` al `NODE_PATH` esistente. La demo mostra [l'entry point](examples/adaptive_demo/assets/js/app.js) e [la configurazione esbuild](examples/adaptive_demo/config/config.exs).
3. Dichiara gli eventi e racchiudi i controlli in `<.adaptive_region>`. Collega un adapter che invoca le funzioni di dominio già esistenti.

```elixir
use Phoenix.LiveView

use AdaptiveLiveView,
  adapter: MyApp.ProfileAdapter,
  pause_refresh: [:profile_changed]

adaptive_event "save_profile",
  mode: :deferred, projection: :set, field: :profile, input: :name,
  max_length: 60, coalesce: :latest
```

```heex
<.adaptive_region
  id="profile"
  view={__MODULE__}
  scope={@profile_scope}
  state={@canonical}
  budget={@adaptive_budget}
>
  <p data-adaptive-text="profile">{@canonical.profile}</p>
  <form data-adaptive-event="save_profile">
    <label for="profile-name">Nome</label>
    <input id="profile-name" name="name" />
    <button type="submit" disabled data-adaptive-until-mounted>Salva</button>
  </form>
  <p data-adaptive-status aria-live="polite"></p>
</.adaptive_region>
```

- L'[adapter](lib/adaptive_live_view/adapter.ex) ricava l'identità dal socket, autorizza ogni risorsa e restituisce lo stato canonico con una versione crescente. Registra mutazione ed esito nella stessa transazione e deduplica usando identità e ID operazione. La [demo SQLite](examples/adaptive_demo/lib/adaptive_demo/board.ex) mostra questo schema.
- `scope` identifica sessione e proiezione ed è visibile al browser. Usane uno privo di credenziali e ruotalo quando cambia l'identità. `state` contiene solo la proiezione necessaria alla regione. In una lista append usa l'ID dell'operazione come ID canonico dell'elemento per il mittente.
- `pause_refresh` accetta notifiche atomiche di invalidazione, per esempio `:profile_changed`. Il gateway salta le ripetizioni in Degraded e ripresenta una notifica per tipo quando riprende la capacità. Il relativo `handle_info/2` deve rileggere lo stato corrente. Puoi usare `AdaptiveLiveView.mode(socket)` per governare altro lavoro nel codice applicativo.
- Mantieni le normali binding Phoenix per le azioni che richiedono risposta autorevole immediata. Gli eventi e i componenti Phoenix standard della demo si trovano fuori dalla regione gestita dall'hook. [Lifecycle LiveView](https://phoenix-live-view.hexdocs.pm/Phoenix.LiveView.html#attach_hook/4) · [Interoperabilità JavaScript](https://phoenix-live-view.hexdocs.pm/js-interop.html)

## Configura il segnale di capacità

```elixir
# config/runtime.exs
config :adaptive_live_view, AdaptiveLiveView.Governor,
  scheduler: [high: 0.90, low: 0.65],
  interval_ms: 500,
  enter_ms: 1_000,
  stable_ms: 4_000,
  recovery_ms: 4_000,
  normal: [batch: 8, work: 96, concurrent: 16],
  recovery: [batch: 2, work: 12, concurrent: 3]
```

Con questa configurazione il nodo entra in **Degraded** dopo un secondo al 90% o oltre. Quando i segnali sono sotto il 65% per quattro secondi passa in **Recovery**, poi in **Normal** dopo altri quattro secondi sotto soglia. Il governor pubblica un solo cambio di modalità via PubSub per transizione. Le LiveView attive già integrate ricevono l'evento `adaptive:capacity` sul loro socket. Dalla prima apertura il browser ha già il runtime e il budget nel markup. In caso di timeout o perdita di connessione può continuare localmente anche se il segnale del server tarda ad arrivare. [Misura degli scheduler BEAM](https://www.erlang.org/doc/apps/erts/erlang.html#system_flag_scheduler_wall_time)

La percentuale è la frazione di tempo occupato degli scheduler BEAM normali del nodo. Per rappresentare un'altra risorsa, pubblica un rapporto normalizzato dal tuo monitoraggio backend.

```elixir
AdaptiveLiveView.Governor.report_pressure(:db_pool, used_connections / pool_size,
  ttl_ms: 10_000
)

AdaptiveLiveView.Governor.diagnostics()
```

Un segnale sopra la sua soglia alta può avviare Degraded. Per uscire, i segnali disponibili devono essere sotto la rispettiva soglia bassa. Un segnale esterno scade al TTL. I limiti `work` e `concurrent` sono rispettivamente il lavoro ammesso per finestra di un secondo e la concorrenza del gateway sul nodo. La modalità degradata blocca le nuove ammissioni, mentre le transazioni già ammesse possono terminare. Telemetry espone `[:adaptive_live_view, :governor, :sample]`, `[:adaptive_live_view, :governor, :transition]`, `[:adaptive_live_view, :sync, :stop]` e `[:adaptive_live_view, :refresh, :paused]`.

## Quando abilitarlo

- **Buon candidato:** modifica di un campo, preferiti, stato di un toggle. Se conta solo lo stato desiderato finale, il coalescing riduce le scritture complessive.
- **Dipende dal carico:** chat e commenti mantengono ogni operazione. L'utente continua a lavorare durante la pressione, mentre il vantaggio totale dipende dalla dimensione della proiezione, dalla quantità di batch e dal costo delle notifiche.
- **Lascia server-only:** pagamenti, permessi, credenziali e operazioni che richiedono conferma immediata. Usa `pause_refresh` solo per notifiche sostituibili con una rilettura.

Il runtime adotta IndexedDB anche in modalità normale per conservare gli ID attraverso timeout e transizioni. Il costo iniziale include JavaScript, memoria e accessi locali. La pagina aperta funziona offline dopo il mount. Una nuova navigazione o un reload richiedono connettività. La capacità è per nodo e riguarda le sole LiveView che hanno scelto di integrarsi. Le connessioni e i processi LiveView restano attivi.

## Benchmark e profilazione

I [test Chromium](examples/adaptive_demo/browser/README.md) confrontano baseline nativa, Adaptive in Normal, Adaptive in Degraded e il costo fino allo svuotamento del backlog. Il [profiler BEAM e SQLite](examples/adaptive_demo/bench/README.md) misura CPU, memoria, riduzioni, render, mailbox, query e scritture per fase. Il profiler browser misura bundle, startup, CPU e heap, byte WebSocket, feedback UI e conferma canonica. Il [report delle misure](examples/adaptive_demo/bench/results.md) riporta i costi in Normal, i risparmi durante la pressione, il drain e il carico misto in cui il costo totale aumenta.

```sh
mix deps.get
mix test
cd examples/adaptive_demo
mix test
```
