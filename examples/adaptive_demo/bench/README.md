# Profilazione della demo Phoenix

I comandi di questa pagina partono da `examples/adaptive_demo`. Compila gli asset prima di avviare il server di misura.

```sh
mix deps.get
mix assets.setup
mix compile
mix esbuild adaptive_demo --minify
PORT=4121 ADAPTIVE_BENCH_METRICS_PORT=4122 ERL_FLAGS="+S 4:4" \
  mix run --no-start --no-halt bench/server.exs
```

Lo script apre un SQLite separato in `tmp/`, applica le migrazioni e avvia Phoenix su loopback. Il listener di profilazione è separato dal server web e dalla configurazione dell'applicazione. Imposta `ADAPTIVE_DEMO_DATABASE` per scegliere il file SQLite. Compila gli asset con le stesse opzioni per tutte le varianti da confrontare.

Da `examples/adaptive_demo/browser`, esegui il carico Chromium.

```sh
npm ci
ADAPTIVE_DEMO_URL=http://127.0.0.1:4121 \
ADAPTIVE_BENCH_METRICS_URL=http://127.0.0.1:4122 \
CHROMIUM_PATH=/usr/bin/chromium npm run profile
```

Il [README del browser](../browser/README.md) descrive i carichi, i profili Chromium e la scelta dell'eseguibile.
Il [report delle misure](results.md) riporta i risultati, compreso il carico misto in cui il costo totale dell'adattamento supera quello nativo.

## Misure raccolte

| Campo | Misura |
| --- | --- |
| `duration_ms` | Durata della fase sul server |
| `cpu_ms` | CPU cumulata del runtime Erlang sui suoi thread |
| `scheduler_utilization_percent` | Rapporto tra tempo attivo e tempo totale degli scheduler ordinari online nella fase |
| `reductions` | Lavoro BEAM contabilizzato durante la fase |
| `beam_*_bytes` e `rss_bytes` | Memoria del runtime e RSS del processo da Linux `/proc` |
| `run_queue` e `process_count` | Coda runnable e numero di processi BEAM |
| `live_view_*` | LiveView connesse della demo, memoria dei relativi processi e lunghezza delle loro mailbox |
| `lv_native_event`, `lv_adaptive_event`, `lv_render` | Span Telemetry di eventi e render effettivi |
| `sql`, `sql_read`, `sql_write`, `sql_other` | Chiamate SQL, incluse transazioni, con tempo totale, in coda e nel driver |
| `adaptive_sync` e `paused_refresh` | Richieste al gateway, operazioni ricevute nei batch e refresh sospesi |

Il profiler legge le gauge all'inizio, alla fine e ogni 100 ms nella fase. Imposta `ADAPTIVE_BENCH_SAMPLE_MS` per cambiare l'intervallo. I picchi si riferiscono ai campioni, mentre i contatori Telemetry sono cumulativi e restituiti come differenze per fase. Le scritture SQL contano gli statement e possono includere un ledger di idempotenza e una revisione per ogni mutazione applicativa. I tempi SQL e dei callback si sovrappongono alle misure di CPU. [Telemetry LiveView](https://phoenix-live-view.hexdocs.pm/telemetry.html) · [Statistiche Erlang](https://www.erlang.org/doc/apps/erts/erlang.html#statistics/1)

Per misurare una fase manuale, delimitala con due richieste. `GET /snapshot` fornisce i valori cumulativi grezzi. `GET /footprint` misura gli artefatti BEAM della libreria e la memoria dei processi nel suo albero di supervisione, con il numero di scheduler della prova.

```sh
curl -fsS -X POST http://127.0.0.1:4122/phase/start
curl -fsS http://127.0.0.1:4121/ -o /dev/null
curl -fsS -X POST http://127.0.0.1:4122/phase/finish
curl -fsS http://127.0.0.1:4122/footprint
```

## Soglia CPU con browser collegati

Per questa prova riavvia il server di misura con `ADAPTIVE_DEMO_SCHEDULER=true` e quattro scheduler. La fixture può avviare 32 processi BEAM che occupano gli scheduler per qualche secondo. `GET /diagnostics` restituisce la pressione osservata dal governor.

```sh
ADAPTIVE_DEMO_SCHEDULER=true PORT=4121 ADAPTIVE_BENCH_METRICS_PORT=4122 \
ERL_FLAGS="+S 4:4" mix run --no-start --no-halt bench/server.exs
```

```sh
curl -fsS -X POST 'http://127.0.0.1:4122/pressure/start?workers=32&duration_ms=4500'
curl -fsS http://127.0.0.1:4122/diagnostics
curl -fsS -X POST http://127.0.0.1:4122/pressure/stop
```

Il test automatico apre più sessioni Chromium e verifica il passaggio a Degraded, la persistenza locale e il drain dopo il calo di pressione. Il carico CPU artificiale serve a provocare la soglia e compare nelle misure di questa fase.

Dalla directory `browser`, con il server di misura appena avviato:

```sh
ADAPTIVE_DEMO_URL=http://127.0.0.1:4121 \
ADAPTIVE_BENCH_METRICS_URL=http://127.0.0.1:4122 \
ADAPTIVE_SCHEDULER_USERS=12 CHROMIUM_PATH=/usr/bin/chromium npm run pressure
```

## Hotspot delle mutazioni con eprof

La fixture separata esegue 100 mutazioni di profilo con ledger e revisione. Il filtro EProf mostra i punti più costosi nel modulo condiviso dalla baseline e dalla versione adattiva.

```sh
mkdir -p tmp
ADAPTIVE_DEMO_DATABASE="$PWD/tmp/profile_eprof.db" ERL_FLAGS="+S 4:4" \
  mix profile.eprof --matching AdaptiveDemo.Board bench/profile_board.exs
```

Le percentuali sono relative alle funzioni tracciate. Il tracing modifica i tempi di esecuzione. Usa le fasi Chromium per i confronti end-to-end.
