# logi_map — MouseMap

**MouseMap** è un'app nativa macOS da menu bar per gestire **mouse Logitech
compatibili** (profilo curato per MX Master 3S) **senza Logi Options+**.

È pensata per chi vuole configurare il dispositivo direttamente, oppure per i
casi in cui Logi Options+ non applica correttamente le impostazioni al mouse.

---

## Cos'è, in pratica

Ci sono due livelli distinti, spesso confusi:

1. **Configurazione del mouse (HID++)** — scritta nella configurazione del
   dispositivo: mappatura dei controlli, DPI, SmartShift, batteria, firmware.
   È lo stesso canale usato da Logi Options+.
2. **Rimappatura a livello di sistema (CGEventTap)** — l'app intercetta i tasti
   extra del mouse e li traduce in scorciatoie o azioni macOS.

MouseMap copre entrambi i livelli. Le mappature HID++ hanno però un
comportamento importante: **non sono permanenti**. Un sonno o una riconnessione
del mouse possono azzerarle; per questo l'app le **riapplica automaticamente**
all'avvio e a ogni riconnessione, e consiglia l'**avvio al login**.

---

## Funzioni

- **Pannello Dispositivo** (menu → *Dispositivo…*)
  - modello, firmware, batteria
  - **DPI** con slider e Applica
  - **SmartShift**: free-spin / ratchet + soglia
  - **Mappatura nel mouse**: per ogni controllo si sceglie la destinazione e si
    preme *Scrivi nel mouse*
  - *Ripristina default* e *Ricarica*
- **Riapplicazione automatica** delle mappature all'avvio e dopo ogni
  riconnessione/risveglio, con verifica periodica.
- **Rimappatura via app** dei tasti laterali e del pollice verso scorciatoie,
  azioni di sistema o apertura applicazioni.
- **Finestra Permessi** con stato live e richiesta dei soli permessi mancanti.
- **Avvio al login** tramite `SMAppService`.
- **Log** in `~/Library/Logs/MouseMap.log`.

---

## Controlli supportati

I controlli HID++ esposti dai mouse Logitech compatibili (esempio MX Master 3S):

| Controllo | CID |
|---|---|
| Click sinistro | `0x0050` |
| Click destro | `0x0051` |
| Click centrale (rotella) | `0x0052` |
| Laterale indietro | `0x0053` |
| Laterale avanti | `0x0056` |
| Tasto pollice / gesture | `0x00C3` |
| SmartShift (pulsante sotto la rotella) | `0x00C4` |
| Thumbwheel | `0x00D7` (scroll, non è un tasto) |

Le destinazioni si scelgono liberamente nel pannello *Dispositivo*: la
mappatura viene scritta nel mouse e mantenuta viva dall'app.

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
| `0x0003` | DEVICE_FW_VERSION | firmware (formato BCD) |
| `0x0005` | DEVICE_NAME | nome |
| `0x1004` | BATTERY_STATUS | batteria |
| `0x2110` | SMART_SHIFT | modo + soglia |
| `0x2201` | ADJUSTABLE_DPI | DPI |
| `0x1B04` | REPROG_CONTROLS_V4 | mappatura controlli |

La mappatura usa `setCidReporting`:

```
11 FF <R> 3A <cidHi> <cidLo> <flags> <targetHi> <targetLo>
flags 0x02 = applica la mappatura nel mouse (nessun divert)
flags 0x03 = diverti l'evento all'host (lo gestisce l'app)
```

### Event tap

Per i tasti che non sono controlli HID++ (o per azioni macOS) l'app usa un
`CGEventTap` su `otherMouseDown/Up/Dragged`, consuma l'evento e invia la
scorciatoia scelta. Gli eventi sintetici sono marcati per evitare loop.

---

## Requisiti

- macOS 13 o superiore.
- Command Line Tools / Xcode per compilare.
- Mouse Logitech con HID++ 2.0 (profilo curato per MX Master 3S; altri mouse
  usano un profilo generico).

---

## Build e installazione

```sh
./build.sh      # compila MouseMap.app con firma stabile
./install.sh    # compila, copia in /Applications e avvia
```

La firma preferisce un'identità **Apple Development** (trusted, requisito TCC
stabile anche dopo i rebuild). In mancanza usa un certificato locale creato in
`signing/`.

Per la firma locale la password del keychain si passa via ambiente:

```sh
SIGN_KEYCHAIN_PASS='...' ./build.sh
```

Se il keychain non esiste, `build.sh` ne genera uno con una password casuale e
la salva in `signing/keychain-pass` (escluso da git).

> `signing/` contiene chiavi private ed è escluso da git: non committarla.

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
di riavviare l'app: è necessario.

---

## Uso

1. Avvia MouseMap: icona nella barra dei menu.
2. **Dispositivo…** per firmware, batteria, DPI, SmartShift e mappature.
3. **Permessi…** se qualche voce è ✗.
4. **Rilevamento tasti** per scoprire il numero di un tasto non mappato.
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
./hidpp_probe mapwheel      # esempio: rotella -> SmartShift
./hidpp_probe maprear       # esempio: tastino -> click centrale
./hidpp_probe restoreall    # ripristina i default
```

---

## Firmware

Le release firmware Logitech possono modificare il comportamento del dispositivo
e **azzerare le mappature HID++**. Se si aggiorna, è sufficiente riavviare
MouseMap perché le mappature configurate vengano riapplicate.

---

## Troubleshooting

**I tasti non vengono rilevati**
Controlla `Accessibilità` e `Monitoraggio input`. Se hai appena attivato il
secondo, riavvia MouseMap.

**Il mouse non compare**
Riconnettilo, poi menu → *Dispositivo…* (rileva di nuovo) o *Ricarica*.

**Le mappature sono tornate ai default**
Il mouse può azzerarle a sonno/riconnessione. Verifica che MouseMap sia in
esecuzione e che *Avvia al login* sia attivo: l'app le riscrive entro pochi
secondi.

**Firmware, DPI o batteria sbagliati**
Controlla `~/Library/Logs/MouseMap.log` e usa `probe/hidpp_probe` per leggere le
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

---

## Licenza

MIT — vedi [LICENSE](LICENSE).
