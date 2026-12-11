# logi_map — MouseMap

**MouseMap** è una piccola app nativa macOS da menu bar per gestire il
**Logitech MX Master 3S** senza Logi Options+.

Nasce da un problema concreto: Options+ si apriva ma le impostazioni non
venivano applicate al mouse. MouseMap parla direttamente il protocollo
**HID++ 2.0** del dispositivo e usa un **CGEventTap** per il resto.

---

## Cos'è, in pratica

Due cose diverse, spesso confuse:

1. **Configurazione del mouse (HID++)** — scritta nella memoria/configurazione
   del dispositivo: mappatura dei controlli, DPI, SmartShift, batteria,
   firmware. È la stessa cosa che fa Options+.
2. **Rimappatura a livello di sistema (CGEventTap)** — l'app intercetta i tasti
   extra del mouse e li traduce in scorciatoie o azioni macOS. Qui il mouse non
   c'entra: è macOS che riceve l'evento.

MouseMap fa entrambe, con un limite importante: le mappature HID++ **non sono
permanenti**. Un sonno o una riconnessione del mouse le azzera. Per questo
l'app le **riapplica automaticamente** all'avvio e a ogni riconnessione, e per
questo conviene tenerla in esecuzione con l'**avvio al login**.

---

## Funzioni

- **Pannello Dispositivo** (menu → *Dispositivo…*)
  - modello, firmware (`RBM22.01_0006`), batteria (`0x1004`)
  - **DPI** con slider e Applica (`0x2201`)
  - **SmartShift**: free-spin / ratchet + soglia (`0x2110`)
  - **Mappatura nel mouse**: per ogni controllo scegli la destinazione e premi
    *Scrivi nel mouse* (`0x1B04`, `setCidReporting`)
  - *Ripristina default* e *Ricarica*
- **Riapplicazione automatica** delle mappature all'avvio e dopo ogni
  riconnessione/risveglio, con verifica periodica.
- **Rimappatura via app** dei tasti laterali e del pollice verso scorciatoie,
  azioni di sistema o apertura app.
- **Finestra Permessi** con stato live e richiesta dei soli permessi mancanti.
- **Avvio al login** tramite `SMAppService` (attivo di default).
- **Log** in `~/Library/Logs/MouseMap.log`.

---

## Configurazione attuale del mouse

| Controllo | CID | Destinazione |
|---|---|---|
| Click sinistro | `0x0050` | click sinistro |
| Click destro | `0x0051` | click destro |
| Rotella (click centrale) | `0x0052` | **SmartShift** `0x00C4` |
| Laterale indietro | `0x0053` | indietro |
| Laterale avanti | `0x0056` | avanti |
| Tasto pollice | `0x00C3` | tasto pollice |
| Pulsante sotto la rotella | `0x00C4` | **click centrale** `0x0052` |
| Thumbwheel | `0x00D7` | scroll orizzontale (non è un tasto) |

Risultato: **click rotella → free-spin/ratchet**, **tastino sotto → click
centrale**, il tutto scritto nel mouse e mantenuto vivo dall'app.

---

## Come funziona (tecnico)

### Trasporto HID++

Il mouse espone una collezione HID vendor:

```
usage page 0xFF43 / usage 0x0202
report ID 0x11, 20 byte incluso l'ID
```

Sopra ci gira **HID++ 2.0**:

```
11 FF <featureIndex> <(fn << 4) | swID> <parametri…>
```

Le feature vengono scoperte a runtime con `ROOT.getFeature` (feature `0x0000`):

| Feature | ID | Uso |
|---|---|---|
| `0x0003` | DEVICE_FW_VERSION | firmware (BCD, es. `RBM22.01_0006`) |
| `0x0005` | DEVICE_NAME | nome |
| `0x1004` | BATTERY_STATUS | batteria |
| `0x2110` | SMART_SHIFT | modo + soglia |
| `0x2201` | ADJUSTABLE_DPI | DPI |
| `0x1B04` | REPROG_CONTROLS_V4 | mappatura controlli |

La mappatura dei controlli usa `setCidReporting`:

```
11 FF 09 3A <cidHi> <cidLo> <flags> <targetHi> <targetLo>
flags 0x02 = applica la mappatura nel mouse (nessun divert)
flags 0x03 = diverti l'evento all'host (lo gestisce l'app)
```

### Event tap

Per i tasti che non sono controlli HID++ (o per azioni macOS) l'app usa un
`CGEventTap` su `otherMouseDown/Up/Dragged`, consuma l'evento e invia la
scorciatoia scelta. Gli eventi sintetici sono marcati per evitare loop.

---

## Requisiti

- macOS 13 o superiore (testato su macOS 27 Apple Silicon).
- Command Line Tools / Xcode per compilare.
- MX Master 3S (o mouse Logitech compatibile; il profilo nominato è per MX
  Master 3S).

---

## Build e installazione

```sh
./build.sh      # compila MouseMap.app con firma stabile
./install.sh    # compila, copia in /Applications e avvia
```

La firma preferisce un'identità **Apple Development** (trusted, requisito TCC
stabile anche dopo i rebuild). In mancanza usa un certificato locale creato in
`signing/`; quest'ultimo **non è affidabile per TCC** su tutte le versioni.

> `signing/` contiene la chiave privata ed è escluso da git: non committarla.

---

## Permessi

Concessi una volta, restano legati alla firma:

| Permesso | Serve per |
|---|---|
| **Accessibilità** | event tap (intercettare i tasti) |
| **Monitoraggio input** | leggere/scrivere HID++ |
| **Iniezione eventi** | inviare scorciatoie e click sintetici |

Il menu mostra lo stato (`✓`/`✗`) e la finestra **Permessi…** permette di
richiederli uno alla volta. Dopo il permesso di Monitoraggio input macOS chiede
di riavviare l'app: fallo.

---

## Uso

1. Avvia MouseMap: icona mouse nella barra dei menu.
2. **Dispositivo…** per firmware, batteria, DPI, SmartShift e mappature.
3. **Permessi…** se qualche voce è ✗.
4. **Rilevamento tasti** per scoprire quale numero manda un tasto non mappato.
5. **Avvia al login** per mantenere le mappature dopo sonno/riconnessione.

---

## Probe HID++ (`probe/`)

CLI di servizio per leggere/scrivere il device senza l'app:

```sh
cd probe
swiftc -O -swift-version 5 -target arm64-apple-macos13.0 -o hidpp_probe main.swift

./hidpp_probe fw            # firmware
./hidpp_probe dpi           # DPI
./hidpp_probe batteryprobe  # feature batteria
./hidpp_probe cids          # controlli + mappature attuali
./hidpp_probe mapwheel      # rotella -> SmartShift
./hidpp_probe maprear       # tastino -> click centrale
./hidpp_probe restoreall    # ripristina i default
```

---

## Firmware

Ultima release Logitech per MX Master 3S: **22.2.9** (fix scroll), febbraio
2025. La `22.1.6` installata funziona; l'aggiornamento è opzionale e può
azzerare le mappature (l'app le riapplica al riavvio).

---

## Troubleshooting

**I tasti non vengono rilevati**
Controlla `Accessibilità` e `Monitoraggio input`. Se hai appena attivato il
secondo, riavvia MouseMap.

**Il mouse non compare**
Riconnettilo, poi menu → *Dispositivo…* (rileva di nuovo) o *Ricarica*.

**Le mappature sono tornate ai default**
Il mouse le azzera a sonno/riconnessione. Verifica che MouseMap sia in
esecuzione e che *Avvia al login* sia attivo. L'app le riscrive entro pochi
secondi.

**Firmware/DPI/batteria sbagliati**
Guarda `~/Library/Logs/MouseMap.log` e usa `probe/hidpp_probe` per leggere le
risposte grezze.

---

## Limiti e sviluppi futuri

- Non implementa gesti direzionali né Logi Flow.
- Non ha profili per applicazione.
- Il pannello è ottimizzato per MX Master 3S; altri mouse hanno profilo
  generico.

Fasi future: azioni/scorciatoie unificate nella UI, profili per app, gesti.

---

## Struttura

| File | Ruolo |
|---|---|
| `main.swift` | app completa: menu bar, event tap, HID++, pannelli |
| `Info.plist` | bundle (`LSUIElement`, identifier) |
| `build.sh` | compilazione + firma stabile |
| `install.sh` | build + copia in `/Applications` + avvio |
| `diagnose.sh` | raccolta diagnostica |
| `probe/main.swift` | CLI HID++ di servizio |
