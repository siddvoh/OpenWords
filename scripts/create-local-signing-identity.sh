#!/usr/bin/env bash
set -euo pipefail

identity_name="${OPENWORDS_LOCAL_SIGNING_IDENTITY:-OpenWords Local Code Signing}"
keychain="${OPENWORDS_KEYCHAIN:-$HOME/Library/Keychains/login.keychain-db}"
work_dir="$(mktemp -d /private/tmp/openwords-codesign.XXXXXX)"

cleanup() {
  rm -rf "$work_dir"
}
trap cleanup EXIT

if security find-identity -v -p codesigning "$keychain" | grep -Fq "\"$identity_name\""; then
  echo "Code signing identity already exists: $identity_name"
  exit 0
fi

cert="$work_dir/openwords-local.crt"
key="$work_dir/openwords-local.key"
p12="$work_dir/openwords-local.p12"
p12_password="openwords-local"

/opt/homebrew/bin/openssl req \
  -x509 \
  -newkey rsa:2048 \
  -sha256 \
  -nodes \
  -days 3650 \
  -subj "/CN=$identity_name/" \
  -addext "basicConstraints=critical,CA:true" \
  -addext "keyUsage=critical,digitalSignature,keyCertSign" \
  -addext "extendedKeyUsage=codeSigning" \
  -keyout "$key" \
  -out "$cert"

/opt/homebrew/bin/openssl pkcs12 \
  -export \
  -legacy \
  -inkey "$key" \
  -in "$cert" \
  -name "$identity_name" \
  -passout "pass:$p12_password" \
  -out "$p12"

security import "$p12" \
  -k "$keychain" \
  -P "$p12_password" \
  -T /usr/bin/codesign \
  -T /usr/bin/security

security add-trusted-cert \
  -d \
  -r trustRoot \
  -p codeSign \
  -k "$keychain" \
  "$cert"

security set-key-partition-list \
  -S apple-tool:,apple:,codesign: \
  -s \
  -k "" \
  "$keychain" >/dev/null 2>&1 || true

echo "Created code signing identity: $identity_name"
