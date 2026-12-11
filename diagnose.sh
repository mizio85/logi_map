#!/bin/zsh
# Raccolta diagnostica rapida per MouseMap.
set -uo pipefail

APP="/Applications/MouseMap.app"
[[ -d "$APP" ]] || APP="/Users/maurizio/Progetti/MouseMap/MouseMap.app"

echo "== Processo =="
pgrep -fl "MouseMap.app/Contents/MacOS/MouseMap" || echo "NON in esecuzione"

echo
echo "== Bundle =="
echo "$APP"
codesign -dv --verbose=2 "$APP" 2>&1 | grep -E "Identifier|Signature|CDHash|TeamIdentifier" || true
lsappinfo list 2>/dev/null | grep -B1 -A3 -i mousemap | head -12

echo
echo "== Log (ultime 30 righe) =="
tail -30 "$HOME/Library/Logs/MouseMap.log" 2>/dev/null || echo "nessun log"

echo
echo "== Conflitti Logitech =="
pgrep -fl "logioptionsplus|LogiPluginService" || echo "nessun processo Logitech attivo"

echo
echo "== Mouse collegati =="
ioreg -r -c IOHIDDevice -l 2>/dev/null | grep -E '"Product" =|"Transport" =' | grep -B1 -iE "mouse|master" | head -10

echo
echo "== Preferenze =="
defaults read com.maurizio.mousemap 2>/dev/null || echo "nessuna preferenza"
