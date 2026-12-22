#!/usr/bin/env bash
#
# Assembles the third-party licence notices from the licence files of the exact
# versions that were built. Printed to stdout; build.sh writes it into the app.
#
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

show() { # show <component> <license> <file>
  [[ -f "$3" ]] || { echo "missing licence file: $3" >&2; exit 1; }
  printf '\n---\n\n## %s\n\nLicense: %s\n\n```text\n' "$1" "$2"
  cat "$3"
  printf '\n```\n'
}

cat <<'HEADER'
# Third-Party Notices

DeckShell is built with the following open-source components. Their licences are
reproduced below as required by each one. DeckShell itself is licensed under the
Apache License 2.0 (see the `LICENSE` file).
HEADER

V="$ROOT/Vendor"
C="$ROOT/.build/checkouts"

show "SwiftTerm" "MIT" "$V/SwiftTerm/LICENSE"
show "Citadel" "MIT" "$V/Citadel/LICENSE"
for name in swift-nio-ssh swift-nio swift-nio-ssl swift-log BigInt swift-crypto swift-asn1 swift-atomics swift-collections swift-system swift-argument-parser swift-docc-plugin swift-docc-runtime SymbolKit swift-crypto-extras swift-asn1 swift-nio-transport-services swift-numerics; do
  dir="$C/$name"
  [[ -d "$dir" ]] || continue
  file=$(ls "$dir" | /usr/bin/grep -iE '^(LICENSE|LICENCE|COPYING)(\.txt|\.md)?$' | head -n 1 || true)
  [[ -n "$file" ]] || continue
  show "$name" "Apache 2.0 (see file)" "$dir/$file"
done
show "FreeRDP / WinPR" "Apache 2.0" "$(ls -d "$V"/_build/src/FreeRDP-*/LICENSE | head -n 1)"
show "OpenSSL 3" "Apache 2.0" "$(ls -d "$V"/_build/src/openssl-*/LICENSE.txt | head -n 1)"
show "libcurl (system library, not redistributed)" "curl License" "$ROOT/Scripts/notices/curl-LICENSE.txt"
