#!/bin/sh
# Writes the SHA-256 of each alternera_wasm_host archive of a release into
# the framework's priv/native/checksums.term, which
# `mix alternera.wasm_host --fetch` checks a download against. Run it once
# the release workflow has made the release (a draft is fine: gh reads it),
# commit the file, then publish the packages (CONTRIBUTING.md).
#
#   scripts/host_checksums.sh 0.9.0
set -eu

version="$1"
root="$(cd "$(dirname "$0")/.." && pwd -P)"
out="$root/alternera_plugin_wasm_framework/priv/native/checksums.term"
sums="$(gh release download "v$version" --repo 10e-ab/alternera-wasm --pattern SHA256SUMS --output -)"

# The comments and other versions' sums stay; this version's are replaced.
{
  grep -v "^{{\"$version\"," "$out" || true
  echo "$sums" | while read -r sum file; do
    target="${file#alternera_wasm_host-$version-}"
    target="${target%.tar.gz}"
    if [ "$target" = "$file" ]; then
      echo "unexpected file in SHA256SUMS: $file" >&2
      exit 1
    fi
    printf '{{"%s", "%s"}, "%s"}.\n' "$version" "$target" "$sum"
  done
} > "$out.new"

mv "$out.new" "$out"
cat "$out"
