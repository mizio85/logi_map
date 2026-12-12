#!/bin/zsh
# Compila MouseMap.app e la firma con un'identità STABILE e trusted.
# Preferisce un certificato "Apple Development"; in mancanza usa un
# certificato locale (la cui password si passa via SIGN_KEYCHAIN_PASS).
set -euo pipefail
cd "$(dirname "$0")"

APP="MouseMap.app"
SIGN_DIR="$PWD/signing"
LOCAL_IDENTITY="MouseMap Local Signing"
KEYCHAIN="$SIGN_DIR/mousemap.keychain-db"
PASS_FILE="$SIGN_DIR/keychain-pass"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp Info.plist "$APP/Contents/Info.plist"

swiftc -O \
    -swift-version 5 \
    -target arm64-apple-macos13.0 \
    -o "$APP/Contents/MacOS/MouseMap" \
    main.swift

APPLE_IDENTITY=$(security find-identity -v -p codesigning 2>/dev/null \
                  | awk -F'"' '/Apple Development/ {print $2; exit}')

if [[ -n "$APPLE_IDENTITY" ]]; then
    echo "Firma con identità Apple Development: $APPLE_IDENTITY"
    codesign --force --sign "$APPLE_IDENTITY" \
        --identifier com.maurizio.mousemap "$APP"
else
    echo "Nessuna identità Apple Development: uso la firma locale."

    # Password del keychain: ambiente, file locale, oppure nuova casuale.
    if [[ -n "${SIGN_KEYCHAIN_PASS:-}" ]]; then
        KEYCHAIN_PASS="$SIGN_KEYCHAIN_PASS"
    elif [[ -f "$PASS_FILE" ]]; then
        KEYCHAIN_PASS="$(cat "$PASS_FILE")"
    elif [[ -f "$KEYCHAIN" ]]; then
        echo "Keychain locale esistente ma SIGN_KEYCHAIN_PASS non impostata." >&2
        echo "Esporta SIGN_KEYCHAIN_PASS oppure rimuovi $KEYCHAIN." >&2
        exit 1
    else
        KEYCHAIN_PASS="$(openssl rand -hex 16)"
    fi

    mkdir -p "$SIGN_DIR"
    chmod 700 "$SIGN_DIR"

    if [[ ! -f "$KEYCHAIN" ]]; then
        OLD_UMASK=$(umask)
        umask 077
        openssl req -x509 -newkey rsa:2048 -nodes -days 1825 \
            -subj '/CN=MouseMap Local Signing' \
            -addext 'keyUsage=critical,digitalSignature' \
            -addext 'extendedKeyUsage=codeSigning' \
            -keyout "$SIGN_DIR/key.pem" -out "$SIGN_DIR/cert.pem" >/dev/null 2>&1
        openssl pkcs12 -export -legacy \
            -inkey "$SIGN_DIR/key.pem" -in "$SIGN_DIR/cert.pem" \
            -out "$SIGN_DIR/signer.p12" -passout pass:"$KEYCHAIN_PASS" >/dev/null 2>&1
        security create-keychain -p "$KEYCHAIN_PASS" "$KEYCHAIN"
        security unlock-keychain -p "$KEYCHAIN_PASS" "$KEYCHAIN"
        security import "$SIGN_DIR/signer.p12" -k "$KEYCHAIN" -P "$KEYCHAIN_PASS" -T /usr/bin/codesign >/dev/null
        security set-key-partition-list -S apple-tool:,apple: -s -k "$KEYCHAIN_PASS" "$KEYCHAIN" >/dev/null 2>&1
        rm -f "$SIGN_DIR/key.pem" "$SIGN_DIR/signer.p12"
        printf '%s' "$KEYCHAIN_PASS" > "$PASS_FILE"
        chmod 600 "$PASS_FILE"
        umask "$OLD_UMASK"
    else
        security unlock-keychain -p "$KEYCHAIN_PASS" "$KEYCHAIN"
    fi

    codesign --force --keychain "$KEYCHAIN" --sign "$LOCAL_IDENTITY" \
        --identifier com.maurizio.mousemap "$APP"
fi

echo "Creato: $(pwd)/$APP"
codesign -dv --verbose=2 "$APP" 2>&1 | grep -E "Identifier|Authority|TeamIdentifier" || true
