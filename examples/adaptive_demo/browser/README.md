# Prove Chromium

Avvia la demo con un database dedicato dalla directory `examples/adaptive_demo`.

```sh
export ADAPTIVE_DEMO_DATABASE="$PWD/tmp/browser_integration.db"
export PORT=4107
mkdir -p tmp
mix setup
mix phx.server
```

Esegui poi questi comandi in un altro terminale dalla directory `examples/adaptive_demo/browser`.

```sh
npm ci
export ADAPTIVE_DEMO_URL=http://localhost:4107
export CHROMIUM_PATH=/usr/bin/chromium
npm run benchmark
npm test
```

Per usare Chromium di Playwright, installalo con `npx playwright install chromium` e ometti `CHROMIUM_PATH`. La suite richiede Node.js 20 o successivo. Esegui i test e il benchmark in sequenza perché entrambi comandano il governor della demo.

La suite usa Chromium per verificare la validazione locale, il salvataggio senza rete, il reload dopo il ripristino della rete, la condivisione del journal tra schede, l'isolamento al cambio di sessione e il rebase dopo un aggiornamento remoto. Verifica anche il recupero del testo dopo un rifiuto del server e simula la mancata risposta del gateway con socket attivo, la perdita dell'ACK dopo il commit e un errore di quota IndexedDB.

Il benchmark esegue 24 modifiche allo stesso profilo per modalità. Parti da un database vuoto per mantenere costante la dimensione della cronologia chat nelle risposte del server. Il benchmark usa WebSocket effettivi e misura i byte UTF-8 dei payload. `domDiffFrames` conta i frame Phoenix LiveView con contenuto di rendering, escludendo le sole risposte degli hook e i segnali di capacità. La metrica `feedbackMs` va dal click generato nel browser all'aggiornamento del DOM. Il drain comprende la propagazione del cambio di capacità. Il delta della versione canonica misura le mutazioni di dominio durante questa prova su database dedicato. Per variare il numero di salvataggi imposta `ADAPTIVE_BENCHMARK_SAVES` tra 2 e 100.

## Profilo comparativo

Avvia il server di misura da `examples/adaptive_demo`. Ogni avvio con questa configurazione usa un nuovo database SQLite in `tmp/`. La compilazione minificata produce due entrypoint serviti dalla demo, uno per Phoenix nativo e uno per Adaptive LiveView.

```sh
mix deps.get
mix compile
mix assets.setup
mix esbuild adaptive_demo --minify
ERL_FLAGS="+S 4:4" PORT=4121 ADAPTIVE_BENCH_METRICS_PORT=4122 \
  mix run --no-start --no-halt bench/server.exs
```

In un altro terminale, da `examples/adaptive_demo/browser`:

```sh
npm ci
export ADAPTIVE_DEMO_URL=http://127.0.0.1:4121
export ADAPTIVE_BENCH_METRICS_URL=http://127.0.0.1:4122
export CHROMIUM_PATH=/usr/bin/chromium
npm run profile
```

Il profilo confronta Phoenix nativo e Adaptive LiveView in tre round, con quattro sessioni Chromium isolate per gruppo. Ogni sessione effettua 24 salvataggi. Una sessione esterna pubblica inoltre otto aggiornamenti mentre le altre sono aperte. Il segnale della prova comparativa rappresenta una sorgente di pressione al 95%. I client ricevono la transizione via WebSocket. La fase di recupero comprende l'isteresi del governor e lo svuotamento delle code.

Il file `profile-results/**/profile-summary.json` contiene le osservazioni individuali, le misure di caricamento e i contatori per fase. Il profiler registra i byte dei bundle realmente richiesti, le dimensioni gzip calcolate sui bundle, tempo di thread e heap JavaScript tramite CDP, contatori DOM, byte dei frame WebSocket, stima quota di IndexedDB e dimensione logica del journal come JSON UTF-8. Il campionatore sul server restituisce CPU del processo BEAM, riduzioni, run queue, RSS, memoria LiveView, callback, render HEEx e query SQL. La misura del lavoro per fase include le sessioni di controllo e il campionatore attivi.

Ogni utente simula la successiva azione dopo aver osservato il feedback della precedente. In Normal adattivo attende anche l'ACK, per misurare il costo di consegna senza che il coalescing riduca il numero di operazioni. Il p95 del feedback locale e quello della conferma hanno quindi colonne distinte. Per confrontare il costo totale dell'offload somma Degraded e Recovery, considerando il traffico del fanout quando interessa anche la propagazione del segnale.

| Variabile | Valore predefinito | Significato |
|---|---:|---|
| `ADAPTIVE_PROFILE_USERS` | 4 | Sessioni concorrenti per gruppo |
| `ADAPTIVE_PROFILE_SAVES` | 24 | Salvataggi per sessione e fase |
| `ADAPTIVE_PROFILE_MESSAGES` | 0 | Invii chat per sessione e fase, da aggiungere ai salvataggi |
| `ADAPTIVE_PROFILE_BACKGROUND` | 8 | Aggiornamenti inviati dalla sessione esterna per fase di background |
| `ADAPTIVE_PROFILE_ROUNDS` | 3 | Ripetizioni |
| `ADAPTIVE_PROFILE_CPU` | 0 | Usa `1` per salvare lo stack `.cpuprofile` di una pagina per fase |

Per un carico misto riparti con un database vuoto e imposta `ADAPTIVE_PROFILE_MESSAGES=2`. La chat condivisa fa crescere le proiezioni nel corso del test. Esegui le prove con stack CPU in un run dedicato perché il campionamento cambia l'overhead. I contatori client usano il [Chrome DevTools Protocol](https://chromedevtools.github.io/devtools-protocol/tot/Performance/).

## Prova di saturazione reale

Riavvia il server di misura con `ADAPTIVE_DEMO_SCHEDULER=true` e quattro scheduler, mantenendo le stesse porte. Esegui poi `npm run pressure`. Il server di prova avvia 32 worker BEAM per un massimo di 6,5 secondi, misura l'utilizzo degli scheduler e verifica la transizione automatica di due sessioni Chromium già connesse. Imposta `ADAPTIVE_SCHEDULER_USERS` fra 2 e 20 per aumentare il numero di sessioni. I browser accodano le modifiche, osservano Recovery via WebSocket e tornano a Normal nella stessa pagina. Il report è in `scheduler-results/**/scheduler-summary.json`. Esegui questa prova separatamente dalle misure comparative.
