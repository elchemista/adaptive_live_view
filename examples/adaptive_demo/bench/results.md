# Risultati delle prove

Misure su localhost, Intel Core Ultra 5 125H, Elixir 1.20.4, OTP 29 con quattro scheduler online, Phoenix 1.8.17, LiveView 1.2.15, SQLite e Chromium 158.0.8127.107. Gli asset sono minificati. Le prove sono eseguibili con i [comandi del profiler](README.md) e il [runner Chromium](../browser/README.md).

## Costo del runtime

| Misura | Phoenix nativo | Adaptive |
| --- | ---: | ---: |
| Bundle JS minificato | 153.171 B | 166.711 B |
| Bundle JS minificato e gzip | 47.245 B | 51.636 B |
| p50 apertura a socket pronto / socket e journal pronti | 152 ms | 189 ms |
| Heap JS medio per tab, checkpoint dopo il carico normale | 4,46 MB | 4,62 MB |
| Memoria dei processi LiveView connessi, checkpoint dopo il carico normale | 388 kB | 449 kB |

Il delta del bundle è **13.540 B minificati e 4.391 B gzip** con zlib di Node. In Chromium, IndexedDB occupava circa 72 KiB per origin a livello di storage. La dimensione logica del record del journal era circa 480 B con un'operazione e 192 B dopo il drain nel primo round. Il checkpoint server comprende sei LiveView, di cui due per controllo e pubblicazione. Heap, RSS e memoria dei processi variano con garbage collection e allocazioni. Il costo server fisso osservato era circa 105 kB di file BEAM compilati con informazioni di debug e 45–53 kB di memoria per sette processi nell'albero della libreria con quattro scheduler.

## Quattro sessioni concorrenti e 96 salvataggi

Mediane di tre round con quattro sessioni Chromium indipendenti e 24 salvataggi per sessione. Prima della fase Degraded si inietta un segnale di pressione del 95%. La colonna Phoenix sotto segnale usa lo stesso gateway applicativo SQLite con binding e rendering nativi. La prova separata sotto carico CPU reale è descritta più avanti.

| Misura | Phoenix Normal | Phoenix sotto segnale | Adaptive Normal | Adaptive Degraded | Degraded + Recovery |
| --- | ---: | ---: | ---: | ---: | ---: |
| Mutazioni di dominio | 96 | 96 | 96 | 0 | 4 |
| Statement SQL totali | 4.032 | 3.552 | 4.128 | 0 | 123 |
| Statement SQL di scrittura | 288 | 288 | 288 | 0 | 12 |
| Render LiveView (Telemetry) | 540 | 436 | 388 | 0 | 15 |
| CPU BEAM | 1.062 ms | 980 ms | 1.126 ms | 11 ms | 249 ms |
| Payload WebSocket | 69.728 B | 71.716 B | 126.112 B | 0 B | 6.170 B |
| p95 click → feedback DOM | 17,7 ms | 15,4 ms | 7,3 ms | 6,4 ms | — |
| p95 click → conferma canonica | 17,7 ms | 15,4 ms | 30,6 ms | — | — |

Il drain dei quattro salvataggi finali ha richiesto **1,85 s** dal rilascio del segnale, includendo il periodo di stabilità. Il ritorno a Normal è avvenuto in circa 3,19 s. Il batch di ripristino riduce le scritture perché ogni sequenza di 24 salvataggi si riduce a un valore per profilo. La CPU è cumulata sui thread BEAM. Payload e render sono misure distinte. La colonna aggregata somma Degraded e Recovery per round prima di calcolare la mediana. Esclude le fasi separate di fanout e pubblicazione esterna. Il payload WebSocket esclude header e traffico HTTP.

Adaptive Normal ha eseguito lo stesso numero di mutazioni di Phoenix Normal. Il feedback locale è arrivato prima, con conferma canonica più lenta. Il traffico è cresciuto dell'81% e la CPU BEAM del 6% in questa prova. Ogni batch normale restituisce una proiezione canonica e l'app aggiorna anche le altre viste interessate. Payload e fanout vanno misurati sui dati reali dell'app.

## Refresh, carico CPU e messaggi

- **Aggiornamenti in background.** Otto pubblicazioni da un client esterno hanno generato 296 statement SQL, 40 render e 1.984 B verso le quattro viste native. Con `pause_refresh` in Degraded sono rimasti 136 statement e otto render, dovuti al publisher, con 0 B verso le quattro viste misurate. Il profiler ha contato 40 invalidazioni sospese includendo anche la vista di controllo.
- **Carico misto.** Una prova su due sessioni con cinque modifiche profilo e due messaggi ciascuna ha portato le mutazioni da 14 a 6. Il totale adattivo fino al drain ha però richiesto 29.790 B e 256 ms di CPU BEAM contro 8.214 B e 110 ms della baseline sotto segnale. In Degraded il traffico era zero. I messaggi vengono conservati tutti e le risposte includono la proiezione della chat. Questo carico mostra il costo di differire quando il coalescing incide poco.
- **Soglia BEAM reale.** Con `ADAPTIVE_SCHEDULER_USERS=12 npm run pressure`, tutte le 12 sessioni già collegate sono passate in Degraded entro 1,35 s dall'avvio di 32 processi CPU-bound su quattro scheduler. Il governor ha campionato il 100% di utilizzo, la media nella fase di pressione era 99,36% e il picco di run queue campionato era 30. Le pagine hanno salvato localmente con zero batch e zero statement SQL nella fase di pressione. Tutte sono tornate in Normal a coda svuotata, sulle stesse pagine. Questa prova esercita il sensore vero, separatamente dalla simulazione controllata del carico comparativo.
- **Hotspot EProf.** Su 100 mutazioni di profilo in un processo di prova, `Board.query!/2` ha coperto il 54,84% e `Board.apply_operation/2` il 43,07% dei 35,694 ms tracciati nelle funzioni del modulo. Il risultato localizza il lavoro del percorso SQLite. Il tracing modifica i tempi e queste percentuali valgono per il solo modulo filtrato.

La prova scala la concorrenza per parametri e usa la stessa macchina per Chromium e BEAM. Per dimensionare un servizio reale servono misure su hardware, distribuzione di traffico e storage dell'applicazione, oltre a prove di recovery con più nodi.
