# logi_map (MouseMap)

Utility nativa macOS da menu bar per **Logitech MX Master 3S** (e mouse compatibili).
Nasce per sostituire Logi Options+ quando le sue impostazioni non vengono applicate.

## Funzioni

- **Pannello Dispositivo** (menu → *Dispositivo…*):
  - modello, **firmware** (es. `RBM22.01_0006`), **batteria** (HID++ `0x1004`)
  - **DPI** (lettura/scrittura, HID++ `0x2201`)
  - **SmartShift**: free-spin / ratchet + soglia (HID++ `0x2110`)
  - **Mappatura nel mouse**: per ogni controllo scegli la destinazione e premi
    *Scrivi nel mouse* (HID++ `0x1B04`, `setCidReporting`)
- **Riapplicazione automatica** delle mappature all'avvio e dopo ogni
  riconnessione/risveglio: le mappature HID++ **non sono persistenti** nel mouse.
- **Rimappatura via app** (CGEventTap) per i tasti che non sono controlli HID++
  (laterali, pollice) verso scorciatoie/azioni.
- **Finestra Permessi** con stato live e richiesta dei soli permessi mancanti:
  Accessibilità, Monitoraggio input, Iniezione eventi.
- **Avvio al login** (`SMAppService`), attivo per impostazione predefinita.
- Log diagnostico: `~/Library/Logs/MouseMap.log`.

## Configurazione attuale del mouse

Scritta via HID++ e mantenuta viva dall'app:

| Controllo | CID | Destinazione |
|---|---|---|
| Rotella (click centrale) | `0x0052` | SmartShift `0x00C4` |
| Tastino sotto la rotella | `0x00C4` | Click centrale `0x0052` |

> Nota: il mouse azzera queste mappature a sonno/riconnessione. MouseMap deve
> restare in esecuzione (avvio al login) per riapplicarle.

## Build e installazione

```sh
./build.sh      # compila MouseMap.app
./install.sh    # compila, copia in /Applications e avvia
```

La firma preferisce un'identità **Apple Development** (trusted, requisito TCC
stabile). In mancanza usa un certificato locale in `signing/` (escluso da git:
non committare chiavi private).

## Permessi

Concessi una volta sola, restano legati alla firma:

- Accessibilità (event tap)
- Monitoraggio input (HID++)
- Iniezione eventi (scorciatoie/click sintetici)

## Probe HID++

`probe/` contiene una CLI per leggere/scrivere i controlli del mouse:

```sh
cd probe
swiftc -O -swift-version 5 -target arm64-apple-macos13.0 -o hidpp_probe main.swift
./hidpp_probe fw          # firmware
./hidpp_probe dpi         # DPI
./hidpp_probe batteryprobe
./hidpp_probe cids        # controlli + mappature
./hidpp_probe mapwheel    # rotella -> SmartShift
./hidpp_probe maprear     # tastino -> click centrale
./hidpp_probe restoreall  # ripristina i default
```

## Firmware

Ultima release Logitech: **22.2.9** (fix scroll). La 22.1.6 installata è
funzionante; l'aggiornamento è opzionale e può azzerare le mappature (l'app le
riapplica al riavvio).

## Non incluso (fasi future)

- gesti direzionali e Logi Flow
- profili per applicazione

## Struttura

| File | Ruolo |
|---|---|
| `main.swift` | app completa: menu bar, event tap, HID++, pannelli |
| `Info.plist` | bundle (`LSUIElement`) |
| `build.sh` | compilazione + firma stabile |
| `install.sh` | build + copia in `/Applications` + avvio |
| `diagnose.sh` | raccolta diagnostica |
| `probe/` | CLI HID++ di servizio |
