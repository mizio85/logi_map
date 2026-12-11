#!/bin/zsh
# Compila, installa in /Applications e riapre MouseMap.
# Uso: ./install.sh [--reset]
set -euo pipefail
cd "$(dirname "$0")"

RESET="${1:-}"

./build.sh

echo "Chiudo eventuali istanze…"
pkill -f "MouseMap.app/Contents/MacOS/MouseMap" 2>/dev/null || true
sleep 1

rm -rf /Applications/MouseMap.app
cp -R MouseMap.app /Applications/

if [[ "$RESET" == "--reset" ]]; then
    echo "Reset delle voci TCC (evita permessi stantii)…"
    tccutil reset Accessibility com.maurizio.mousemap 2>/dev/null || true
    tccutil reset ListenEvent com.maurizio.mousemap 2>/dev/null || true
fi

open /Applications/MouseMap.app
sleep 2

echo
echo "Installato: /Applications/MouseMap.app"
echo "Log:        $HOME/Library/Logs/MouseMap.log"
echo
echo "Ora, dal menu MouseMap:"
echo "  1. Richiedi permessi evento…"
echo "  2. Impostazioni di Sistema → Privacy e sicurezza → Accessibilità e Monitoraggio input"
echo "  3. Riavvia monitoraggio"
echo
echo "Controlla che nel log compaia: tap attivo=true"
