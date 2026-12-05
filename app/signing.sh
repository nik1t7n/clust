#!/usr/bin/env bash
# A stable code signature for Clust, so macOS keeps its permissions (microphone, files) across
# builds.
#
# Why (2026-12-04): the app was signed ad hoc by the linker, so its identity was the hash of the
# binary, new on every build, and macOS asked for the microphone again after each install.
# A self-signed certificate in the login keychain gives every build the same designated
# requirement (bundle id + certificate), which is what privacy permissions are keyed on.
# Nothing leaves the Mac; the certificate signs only local builds.
#
# Usage: app/signing.sh <bundle>   (build-app.sh calls it)
set -euo pipefail
IDENTITY="Clust Local Signing"
KC="$HOME/Library/Keychains/login.keychain-db"
BUNDLE="$1"

if ! security find-certificate -c "$IDENTITY" "$KC" >/dev/null 2>&1; then
  echo "==> Creating the local signing certificate \"$IDENTITY\" (once)"
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' EXIT
  cat > "$tmp/cfg" <<EOF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $IDENTITY
[ext]
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
basicConstraints = critical, CA:false
EOF
  openssl req -x509 -newkey rsa:2048 -nodes -days 7300 -keyout "$tmp/key.pem" -out "$tmp/cert.pem" -config "$tmp/cfg" 2>/dev/null
  pass="$(openssl rand -hex 16)"
  openssl pkcs12 -export -inkey "$tmp/key.pem" -in "$tmp/cert.pem" -out "$tmp/id.p12" -passout "pass:$pass"
  security import "$tmp/id.p12" -k "$KC" -P "$pass" -T /usr/bin/codesign >/dev/null
fi

ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$BUNDLE/Contents/Info.plist")"
codesign --force --sign "$IDENTITY" --identifier "$ID.clauded" "$BUNDLE/Contents/MacOS/clauded"
codesign --force --sign "$IDENTITY" --identifier "$ID" "$BUNDLE"
codesign -d -r- "$BUNDLE" 2>&1 | grep designated
