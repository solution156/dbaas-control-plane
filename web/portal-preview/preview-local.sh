#!/usr/bin/env bash
# Local preview against the synthetic OIDC/DBaaS contract. Never deploy.
set -euo pipefail
umask 077
cd -- "$(dirname -- "${BASH_SOURCE[0]}")"
test -f dist/index.html || { printf '%s\n' 'Build dist/ first.' >&2; exit 1; }
tls=$(mktemp -d)
trap 'rm -rf -- "$tls"' EXIT
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj '/CN=DBaaS preview local CA' \
  -addext 'basicConstraints=critical,CA:TRUE' -addext 'keyUsage=critical,keyCertSign,cRLSign' \
  -keyout "$tls/root.key" -out "$tls/root.crt" >/dev/null 2>&1
openssl req -new -newkey rsa:2048 -nodes -subj '/CN=127.0.0.1' \
  -keyout "$tls/leaf.key" -out "$tls/leaf.csr" >/dev/null 2>&1
printf '%s\n' 'subjectAltName=IP:127.0.0.1' 'extendedKeyUsage=serverAuth' > "$tls/leaf.ext"
openssl x509 -req -days 2 -in "$tls/leaf.csr" -CA "$tls/root.crt" -CAkey "$tls/root.key" -CAcreateserial \
  -extfile "$tls/leaf.ext" -out "$tls/leaf.crt" >/dev/null 2>&1
openssl verify -CAfile "$tls/root.crt" -verify_ip 127.0.0.1 "$tls/leaf.crt" >/dev/null
printf 'Import only into a disposable browser profile (not OS trust): %s\n' "$tls/root.crt"
node "$PWD/tests/fixture.mjs" "$PWD/dist" "$tls/leaf.key" "$tls/leaf.crt" "${1:-8443}"
