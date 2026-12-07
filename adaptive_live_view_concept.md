# Adaptive LiveView — Concept e protocollo di ricerca

**Stato:** proposta sperimentale, non implementata né validata. Nome provvisorio: `AdaptiveLiveView` / `adaptive_live_view`.

## 1. Missione

Estendere Phoenix LiveView affinché un'applicazione già esistente possa offrire interazioni fluide anche quando il server è sovraccarico, la connessione è lenta o assente. La UI deve reagire immediatamente alle azioni ammissibili, conservare le intenzioni nel browser e sincronizzarle progressivamente quando il backend ha capacità. La priorità è ridurre traffico WebSocket, rendering server, callback superflui e pressione sul database, non migrare l'intera LiveView.

La libreria deve essere generica (social, messaggistica, gestionali, form, marketplace), indipendente da ExGAM ed ExRIM, senza fork di Phoenix o riscrittura della sua implementazione. Lo sviluppatore non dovrebbe mantenere una seconda applicazione JavaScript o duplicare la logica di dominio. Qualora una modifica al codice applicativo sia inevitabile, deve essere minima, dichiarativa e verificabile.

**Principio:** separare il tempo di risposta percepito dall'utente dal tempo di conferma autorevole dell'operazione.

## 2. Ergonomia desiderata (API ipotetica)

```elixir
defmodule MyAppWeb.ProfileLive do
  use MyAppWeb, :live_view # oppure use Phoenix.LiveView
  use AdaptiveLiveView

  adaptive_event "validate", mode: :local_only
  adaptive_event "save_profile", mode: :deferred,
    coalesce: :latest_per_profile
  adaptive_event "send_message", mode: :deferred,
    order: :per_conversation
  adaptive_event "change_password", mode: :server_only

  # I callback Phoenix e la logica di dominio esistenti restano.
end
```

Un installer/configurazione globale registra gli hook Elixir, aggiunge il runtime JavaScript condiviso al LiveSocket, e configura il supervisore/controllore di capacità. Le API sopra non esistono: sono un obiettivo ergonomico. La macro deve poter convivere con i callback, hook e macro applicativi. Per eventi non dichiarati, il default è `:server_only`; la proiezione locale necessaria a ogni evento può essere inferita solo ove dimostrabile o definita dichiarativamente. Nessuna duplicazione manuale JavaScript per ogni pagina.

## 3. Architettura

```mermaid
flowchart TD
    U[Utente / eventi Phoenix] --> R[Adaptive Event Router]
    R -->|Normale o azione server-only| P[Phoenix LiveView originale]
    R -->|Deferibile in modalità locale| J[Journal persistente IndexedDB]
    J --> L[Proiezione locale e UI immediata]
    J --> S[Sync Engine con budget]
    S --> A[Admission Controller]
    A --> D[Handler di dominio autorizzati]
    P --> D
    D --> DB[(Database autorevole)]
    DB --> C[ACK e aggiornamenti canonici]
    C --> B[Reconciliation / rebase]
    B --> L
    G[Resource Governor] --> A
    G -. segnali di capacità / PubSub .-> R
    G -. crediti / cooldown .-> S
```

**Server:** Resource Governor condiviso (run queue, utilizzo scheduler, latenza, memoria, pool DB, errori); Admission Controller con limiti globali/per nodo e priorità; integrazione LiveView mediante `on_mount` e `attach_hook`; gateway di sincronizzazione batch; adattatori di dominio; registro minimo di idempotenza. Niente processo o coda di sincronizzazione dedicata a ogni utente. I processi LiveView esistenti possono rimanere attivi ma devono ridurre lavoro, sottoscrizioni e aggiornamenti non essenziali. L'ibernazione non basta da sola. Se necessario, interrompere selettivamente connessioni con un budget di riconnessione.

**Browser:** router degli eventi, cache delle proiezioni autorizzate, journal IndexedDB, motore ottimistico, sincronizzazione in batch, gestione conflitti, coordinamento tra schede. Il runtime locale deve essere installato e i dati necessari devono essere disponibili prima della crisi. Service Worker/cache per asset e navigazione offline già preparata; non presupporre Background Sync universale. Il JavaScript della libreria è infrastruttura condivisa. Popcorn/LocalLiveView è una strada opzionale per riusare codice Elixir puro nel browser; non è requisito per il primo MVP.

## 4. Stati operativi

| Stato | Comportamento |
|---|---|
| Normal | Phoenix standard; operazioni delegate inviate subito con ID stabile; proiezioni e journal pronti. |
| Degraded | Azioni deferibili locali; sincronizzazione ridotta o zero. Il socket può mantenere heartbeat, segnali di capacità e azioni essenziali. |
| Offline | Modalità locale autonoma; nessuna richiesta necessaria per attivarla. Le operazioni server-only non sono disponibili. |
| Recovery | Ripresa a piccoli batch, entro i crediti concessi, con backoff/jitter e riconciliazione. Ritorno progressivo a Normal. |

Segnali d'ingresso: PubSub, controllo amministrativo, timeout, errori, perdita socket, latenza persistente. Esempio puramente indicativo: soglia ingresso all'80% su un indicatore calibrato, uscita al 60% dopo un intervallo stabile. Non assumere che una percentuale CPU rappresenti da sola la capacità. Usare isteresi, limiti di frequenza, distribuzione dei segnali e fairness. Un governor della stessa BEAM può diventare irraggiungibile: il browser deve rilevare il problema autonomamente; valutare un gateway esterno solo se necessario.

## 5. Semantica delle azioni e UX

| Azione | Risposta locale | Lavoro server differito |
|---|---|---|
| Compilazione/validazione form | Campi, errori locali, anteprima | Validazioni che richiedono DB o autorità |
| Salvataggio profilo | Mostra i nuovi dati subito | Validazione e scrittura; eventuale conflitto |
| Messaggio / commento | Elemento con ID provvisorio nella timeline | Autorizzazione, persistenza, consegna agli altri |
| Like / preferito | Cambio di stato e conteggio proiettato | Scrittura idempotente dello stato desiderato |
| Foto / allegato | Anteprima, ridimensionamento opzionale, blob locale | Upload e associazione; storage esterno opzionale |
| Password, pagamento, prenotazione esclusiva | Nessun falso successo | Verifica online obbligatoria |

L'utente non aspetta il server per continuare a usare la pagina. Un indicatore discreto distingue «salvato sul dispositivo», «in invio», «confermato» e «da correggere». Non mostrare un messaggio come consegnato o un pagamento come riuscito prima della conferma. Le altre persone vedono i cambiamenti solo dopo il commit. Se il journal non può salvare (quota, modalità privata, storage indisponibile), non dichiarare l'azione salvata. La velocità percepita e la verità sullo stato sono due requisiti distinti.

## 6. Protocollo minimo

1. Intercettare l'evento; classificare tramite manifest/policy locale, escludendo eventi non ammessi. Assegnare ID stabile anche in modalità normale per gestire un ACK perso durante il passaggio.
2. Per le azioni deferibili, registrare in una transazione locale l'intenzione e i dati necessari alla proiezione; pubblicare la UI ottimistica senza aspettare il server. Per eventi puramente locali, non creare lavoro remoto inutile.
3. Quando disponibile, il server comunica un budget (es. operazioni, byte, intervallo o crediti). Il client invia batch piccoli e adattivi, senza polling aggressivo. Le azioni urgenti hanno risorse riservate.
4. Il server autentica e autorizza nuovamente, valida payload e precondizioni, deduplica e applica l'azione. Deduplicazione e modifica DB devono essere atomiche; notifiche/effetti esterni richiedono outbox transazionale e/o idempotenza presso il destinatario. Non promettere exactly-once generico.
5. La risposta contiene esiti per ID (`committed`, `rejected`, `conflict`, `retry`), versione canonica, mapping degli ID temporanei e aggiornamenti essenziali. In caso di timeout il client ritenta con lo stesso ID, non ne crea uno nuovo.
6. Il client aggiorna la base canonica e riapplica le intenzioni ancora pendenti (rebase); elimina dal journal solo gli esiti terminali secondo la policy. Non sovrascrivere le modifiche successive con un vecchio diff Phoenix.

Envelope indicativo: `op_id`, `client_id`, `sequence`, `action`, `target_id`, `payload`, `base_version`, `schema_version`, `dependencies`. L'identità autorevole proviene dalla sessione autenticata, non dai campi dichiarati dal browser. Una revisione o una dipendenza causale non sostituisce i controlli autorizzativi.

**Compattazione semantica:** dieci salvataggi sostituibili del medesimo campo possono diventare una sola scrittura del valore finale, se la policy lo consente. Non comprimere messaggi distinti, audit, contatori non idempotenti o azioni con effetti intermedi. Conservare ordine per aggregato/conversazione ove necessario; valutare fairness fra aggregati. Non riprodurre ciecamente `handle_event/3` su un nuovo socket: i callback possono dipendere da assigns obsoleti o effetti esterni. Preferire ingressi di dominio stabili, invocabili anche dal gateway batch; verificare quanto si può riusare senza refactoring.

## 7. Strade tecniche da confrontare

**A — Phoenix nativo + optimistic layer (prima scelta MVP).** `on_mount`, `attach_hook`, hook JS, comandi `Phoenix.LiveView.JS`, regioni `phx-update="ignore"`, proiezioni dichiarative e gateway batch. Verificare intercettazione prima che un evento venga trasmesso, `phx-target`, form, `JS.push`, loading locks, errori, patch simultanei. Gli hook server intervengono troppo tardi per evitare il traffico. `onBeforeElUpdated` non può cancellare un patch: testare regioni isolate e ownership del DOM. Una regione ignorata non deve restare bloccata in modalità normale.

**B — Adapter di trasporto.** Conservare il client LiveView originale, valutare wrapper del Socket/transport per instradare eventi selezionati e risposte. Testare compatibilità con refs, join, heartbeat, timeout, ack, reconnect, diff, componenti e live navigation. Non inventare un ACK Phoenix che dichiari un commit mai avvenuto. Misurare dipendenza da API private e fragilità alle versioni. Abbandonare se richiede ricostruire il protocollo o il renderer.

**C — Popcorn/LocalLiveView.** Riutilizzare codice Elixir compatibile e componenti in regioni locali; verificare build duale automatica, bridge e persistenza. Portare solo funzioni pure/proiezioni e dati esplicitamente esportabili, mai Repo, segreti, sessioni interne o side effect arbitrari. Misurare bundle, startup, RAM e CPU sui dispositivi economici. Se non conveniente, mantenere il piccolo runtime JS di A e generare le proiezioni dalla DSL Elixir.

**D — Alternative:** usare un engine local-first esistente per journal/rebase o un backend di sincronizzazione selettivo. Confrontare ergonomia, licenza, traffico e dipendenze. Evitare un database replicato completo quando basta una proiezione circoscritta.

## 8. Missioni per agenti di ricerca e sviluppo

| Missione | Prova richiesta |
|---|---|
| Agent 1: Phoenix extension | Mini app intatta + macro; dimostrare intercettazione client prima della rete, hook server, componenti, form, DOM e reconnect. Elencare limiti e API pubbliche/private. |
| Agent 2: optimistic runtime | Profilo, like, commenti e chat con IndexedDB; refresh, due schede, patch remoto concorrente, ID temporanei e rebase; comparare A e C. |
| Agent 3: capacity and transport | Misurare saturazione BEAM/DB, segnali di capacità, heartbeat e batch; evitare thundering herd; provare B senza fork. |
| Agent 4: correctness and security | Idempotenza atomica, sessione scaduta, revoca, payload alterato, concorrenza, rifiuto, crash fra commit e ACK, logout/utente diverso, storage pieno, upgrade schema e client obsoleto. |
| Agent 5: benchmark / alternatives | Confrontare Phoenix originale, A, e B/C se fattibili; eseguire test browser reali, carico e recovery; proporre strade alternative con evidenza. |

Per ogni esperimento consegnare codice riproducibile, versioni esatte, comandi, test, misure, fallimenti, cause, limiti di compatibilità, soluzione alternativa e raccomandazione go/no-go. Non assumere valida la proposta: cercare attivamente controesempi e dimostrare il costo minimo di integrazione.

## 9. Criteri di accettazione MVP (obiettivi da misurare)

- Una LiveView standard resta utilizzabile; `use AdaptiveLiveView` e dichiarazioni minime sono sufficienti per gli eventi supportati, senza handler JavaScript specifici per pagina.
- Profile form, like e messaggistica reagiscono localmente anche con rete assente o server intenzionalmente bloccato. Obiettivo orientativo: p95 interazione locale → feedback <100 ms su dispositivo di riferimento; distinguere tempo di feedback e durabilità locale.
- Nessuna operazione già confermata localmente come persistita viene persa nei test di refresh/crash previsti; documentare impossibilità di garantire durabilità contro cancellazione o eviction dello storage. Nessuna duplicazione nei test di retry per mutazioni supportate.
- Ridurre messaggi WebSocket, byte, callback, rendering e scritture DB durante Degraded rispetto alla baseline equivalente; misurare anche lavoro totale fino a svuotamento della coda, non soltanto il picco. La semplice differita sposta il costo; solo coalescing, eliminazione di lavoro inutile, batching e offload possono ridurre il lavoro complessivo.
- Recovery non satura di nuovo il backend; nessuna starvation delle azioni essenziali; convergenza di stato e backlog monitorabili.
- Misurare browser low-end, bundle/startup, p50/p95/p99, CPU scheduler, run queue, memoria, mailbox, connessioni, DB pool, WAL/scritture, byte, errori e tempo di drain. Testare carico crescente, burst, offline/reload, reconnect di massa, perdita di ACK e due dispositivi sullo stesso account.

## 10. Riferimenti verificati e limiti

- Phoenix LiveView, lifecycle hooks: https://phoenix-live-view.hexdocs.pm/Phoenix.LiveView.html
- Phoenix LiveView, JavaScript interoperability: https://phoenix-live-view.hexdocs.pm/js-interop.html
- Phoenix LiveView, optimistic UI: https://phoenix-live-view.hexdocs.pm/syncing-changes.html
- Phoenix LiveView, bindings/DOM ownership: https://phoenix-live-view.hexdocs.pm/bindings.html
- Replicache, mutazioni locali, batch e rebase: https://doc.replicache.dev/concepts/how-it-works
- Popcorn, runtime Elixir nel browser e LocalLiveView: https://github.com/software-mansion/popcorn/
- LocalLiveView, annuncio e limiti di sincronizzazione: https://elixirforum.com/t/localliveview-a-library-for-running-phoenix-liveview-state-in-the-browser-powered-by-popcorn/76449/
- MDN, quote e persistenza dello storage: https://developer.mozilla.org/en-US/docs/Web/API/Storage_API/Storage_quotas_and_eviction_criteria

Questi riferimenti confermano meccanismi singoli, non la fattibilità della combinazione proposta. Non sono stati eseguiti prototipi, test o benchmark. API, soglie e architettura di dettaglio sono proposte, non decisioni vincolanti. In particolare, la compatibilità drop-in universale e il riuso automatico di ogni callback Phoenix non sono dimostrati. Iniziare con la strada A, confrontare B/C solo se portano vantaggi misurabili, e lasciare che le prove definiscano l'API finale.
