#!/bin/sh
# Creates the self-signed "Dash Local Signing" code-signing certificate in the login keychain, the
# identity project.yml signs with. A stable identity keeps macOS privacy grants (screen and system
# audio recording, microphone, calendars) across rebuilds; an ad hoc signature loses them each build.
# Trusting the certificate for code signing asks for your password once.
#
#   scripts/make-signing-cert.sh
set -eu
name="Dash Local Signing"
keychain="$HOME/Library/Keychains/login.keychain-db"

if security find-identity -v -p codesigning | grep -q "\"$name\""; then
  echo "\"$name\" already exists:"
  security find-identity -v -p codesigning | grep "\"$name\""
  exit 0
fi

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

cat >"$tmp/cert.cnf" <<EOF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $name
[ext]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
EOF

# /usr/bin/openssl (LibreSSL) writes a PKCS#12 that `security import` reads; OpenSSL 3's default
# algorithms are rejected.
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$tmp/cert.cnf" \
  -keyout "$tmp/key.pem" -out "$tmp/cert.pem" 2>/dev/null
pass="$(/usr/bin/openssl rand -hex 16)"
/usr/bin/openssl pkcs12 -export -inkey "$tmp/key.pem" -in "$tmp/cert.pem" -name "$name" \
  -out "$tmp/cert.p12" -passout "pass:$pass"

security import "$tmp/cert.p12" -k "$keychain" -P "$pass" -T /usr/bin/codesign
security add-trusted-cert -r trustRoot -p codeSign -k "$keychain" "$tmp/cert.pem"

security find-identity -v -p codesigning | grep "\"$name\""
echo
echo "Next: rebuild Dash, run \`tccutil reset ScreenCapture dev.sessaidi.Dash\` once, then grant access again."
