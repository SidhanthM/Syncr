#!/bin/sh
# Makes this Mac's own code-signing certificate, once, in the login keychain. bundle.sh then signs every local build with it, so macOS
# sees one app across rebuilds and its Accessibility and Bluetooth permissions stick (an ad-hoc signature is a new app each build).
# Self-signed: it means nothing on another Mac. Remove it in Keychain Access, under the name below.
set -eu
name='Syncr Local Signing'
if security find-certificate -c "$name" >/dev/null 2>&1; then echo "Already here: $name"; exit 0; fi
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
password=$(/usr/bin/openssl rand -hex 16)
cat > "$work/cert.cnf" <<CNF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $name
[ext]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
CNF
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$work/cert.cnf" -keyout "$work/key.pem" -out "$work/cert.pem" 2>/dev/null
/usr/bin/openssl pkcs12 -export -name "$name" -inkey "$work/key.pem" -in "$work/cert.pem" -out "$work/id.p12" -passout "pass:$password"
# Only codesign may use the key; macOS asks once, on the first build: Always Allow.
security import "$work/id.p12" -k "$HOME/Library/Keychains/login.keychain-db" -P "$password" -T /usr/bin/codesign >/dev/null
echo "Made: $name. The first build asks to use its key: choose Always Allow."
