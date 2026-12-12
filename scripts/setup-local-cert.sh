#!/bin/bash
set -euo pipefail
umask 077

DRY_RUN=0
for arg in "$@"; do
    case "$arg" in
        --dry-run)
            DRY_RUN=1
            ;;
        *)
            echo "error: unknown option '$arg' (supported: --dry-run)" >&2
            exit 2
            ;;
    esac
done

CERT_NAME="${VOICEDRAFT_CODESIGN_IDENTITY:-VoiceDraft Local Dev}"
TARGET_KEYCHAIN="${VOICEDRAFT_CODESIGN_KEYCHAIN:-$HOME/Library/Keychains/voicedraft-codesign.keychain-db}"
LOGIN_KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"

TMP_DIR="$(mktemp -d)"
CLEANUP_KEYCHAIN=""

cleanup() {
    if [[ -n "$CLEANUP_KEYCHAIN" ]]; then
        security lock-keychain "$CLEANUP_KEYCHAIN" >/dev/null 2>&1 || true
    fi
    rm -rf "$TMP_DIR"
}
trap cleanup EXIT INT TERM

cat > "$TMP_DIR/codesign.cnf" <<EOF
[ req ]
distinguished_name = dn
x509_extensions = codesign_ext
prompt = no

[ dn ]
CN = $CERT_NAME
O = VoiceDraft Local

[ codesign_ext ]
basicConstraints = critical, CA:FALSE
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
EOF

/usr/bin/openssl req -x509 -newkey rsa:2048 -days 3650 -nodes \
    -config "$TMP_DIR/codesign.cnf" \
    -keyout "$TMP_DIR/dev.key" -out "$TMP_DIR/dev.crt" >/dev/null 2>&1

P12_PASS="$(/usr/bin/openssl rand -hex 16)"
/usr/bin/openssl pkcs12 -export \
    -in "$TMP_DIR/dev.crt" -inkey "$TMP_DIR/dev.key" \
    -out "$TMP_DIR/dev.p12" -name "$CERT_NAME" \
    -passout "pass:$P12_PASS" >/dev/null 2>&1

CERT_TEXT="$(/usr/bin/openssl x509 -in "$TMP_DIR/dev.crt" -noout -text)"
echo "$CERT_TEXT" | grep -q "CA:FALSE"
echo "$CERT_TEXT" | grep -q "Digital Signature"
echo "$CERT_TEXT" | grep -q "Code Signing"
/usr/bin/openssl pkcs12 -in "$TMP_DIR/dev.p12" -info -noout -passin "pass:$P12_PASS" >/dev/null 2>&1

if [[ "$DRY_RUN" -eq 1 ]]; then
    DRY_KEYCHAIN="$TMP_DIR/voicedraft-codesign.keychain-db"
    DRY_KC_PASS="$(/usr/bin/openssl rand -hex 16)"
    security create-keychain -p "$DRY_KC_PASS" "$DRY_KEYCHAIN"
    CLEANUP_KEYCHAIN="$DRY_KEYCHAIN"
    security set-keychain-settings -l -u -t 300 "$DRY_KEYCHAIN"
    security unlock-keychain -p "$DRY_KC_PASS" "$DRY_KEYCHAIN"
    security import "$TMP_DIR/dev.p12" -k "$DRY_KEYCHAIN" -P "$P12_PASS" -T /usr/bin/codesign >/dev/null
    security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$DRY_KC_PASS" "$DRY_KEYCHAIN" >/dev/null
    IDENTITY_OUT="$(security find-identity -p codesigning "$DRY_KEYCHAIN")"
    echo "$IDENTITY_OUT" | grep -Fq "$CERT_NAME"
    security lock-keychain "$DRY_KEYCHAIN"
    CLEANUP_KEYCHAIN=""
    printf 'DRY-RUN PASS: verified LibreSSL X.509 extensions, PKCS#12 wrapping, and isolated keychain import for "%s" (no login keychain modified)\n' "$CERT_NAME"
    exit 0
fi

KC_PASS="${VOICEDRAFT_KEYCHAIN_PASSWORD:-}"
if [[ -z "$KC_PASS" ]]; then
    if [[ ! -t 0 ]]; then
        echo "error: VOICEDRAFT_KEYCHAIN_PASSWORD must be set in non-interactive mode" >&2
        exit 1
    fi
    read -r -s -p "Enter password for isolated keychain ($TARGET_KEYCHAIN): " KC_PASS
    echo
fi

mkdir -p "$(dirname "$TARGET_KEYCHAIN")"
if [[ ! -f "$TARGET_KEYCHAIN" ]]; then
    security create-keychain -p "$KC_PASS" "$TARGET_KEYCHAIN"
fi
CLEANUP_KEYCHAIN="$TARGET_KEYCHAIN"
security set-keychain-settings -l -u -t 300 "$TARGET_KEYCHAIN"
security unlock-keychain -p "$KC_PASS" "$TARGET_KEYCHAIN"

# Import key material ONLY into the isolated locked keychain with -T /usr/bin/codesign (never into login.keychain-db).
security import "$TMP_DIR/dev.p12" -k "$TARGET_KEYCHAIN" -P "$P12_PASS" -T /usr/bin/codesign >/dev/null
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$KC_PASS" "$TARGET_KEYCHAIN" >/dev/null

# Trust ONLY the public certificate in the user trust store for Code Signing (prompts once for Touch ID / password).
security add-trusted-cert -r trustRoot -p codeSign -k "$LOGIN_KEYCHAIN" "$TMP_DIR/dev.crt"

# Re-lock isolated keychain immediately and verify identity visibility.
security lock-keychain "$TARGET_KEYCHAIN"
CLEANUP_KEYCHAIN=""
security find-identity -p codesigning "$TARGET_KEYCHAIN" | grep -Fq "$CERT_NAME"
printf 'Configured isolated signing keychain %s with identity "%s"\n' "$TARGET_KEYCHAIN" "$CERT_NAME"
