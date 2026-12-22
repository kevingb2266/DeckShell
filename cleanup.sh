#!/bin/bash
# cleanup.sh — remove what building DeckShell leaves behind.
#
#   ./cleanup.sh            Build output and caches. The dependencies stay, so the
#                           next ./build.sh only has to compile DeckShell itself.
#   ./cleanup.sh --all      Also the dependencies: the downloaded sources and the
#                           compiled native libraries in Vendor/. The next build
#                           starts from scratch and takes as long as a first one.
#   ./cleanup.sh --dry-run  Only show what would be removed and how much space
#                           it frees.
#
# The options can be combined, for example: ./cleanup.sh --all --dry-run
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$ROOT"
if [[ ! -f Package.swift ]]; then
  echo "cleanup.sh: this is not the DeckShell project folder" >&2
  exit 1
fi

usage() {
  sed -n '2,/^set -e/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'
}

REMOVE_ALL=0
DRY_RUN=0
for arg in "$@"; do
  case "$arg" in
    --all|-a) REMOVE_ALL=1 ;;
    --dry-run|-n) DRY_RUN=1 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "cleanup.sh: unknown argument '$arg'" >&2; echo >&2; usage >&2; exit 1 ;;
  esac
done

# Everything here is made by build.sh. Nothing else in the project is touched.
TARGETS=(.build build Sources/CCurl/curl)
if (( REMOVE_ALL )); then
  TARGETS+=(Vendor)
fi

human() {
  awk -v k="$1" 'BEGIN {
    if (k >= 1048576) printf "%.1fG", k / 1048576
    else if (k >= 1024) printf "%.1fM", k / 1024
    else printf "%dK", k
  }'
}

title="Cleaning build output"
if (( REMOVE_ALL )); then title="Cleaning build output and dependencies"; fi
if (( DRY_RUN )); then title="$title (nothing is removed)"; fi
if [[ -t 1 ]]; then BOLD=$'\033[1m'; OFF=$'\033[0m'; else BOLD=""; OFF=""; fi
echo "${BOLD}==> $title${OFF}"

free_before="$(df -k . | awk 'NR == 2 { print $4 }')"
total=0
found=0
for path in "${TARGETS[@]}"; do
  # A fixed relative name inside the project, never anything broader.
  if [[ -z "$path" || "$path" == /* || "$path" == "." || ! -e "$path" ]]; then
    continue
  fi
  size="$(du -sk "$path" | awk '{ print $1 }')"
  total=$((total + size))
  found=1
  printf '   %7s   %s\n' "$(human "$size")" "$path"
  if (( ! DRY_RUN )); then
    rm -rf -- "$path"
  fi
done

if (( ! found )); then
  echo "Nothing to clean."
  exit 0
fi

if (( DRY_RUN )); then
  echo "Would free about $(human "$total")."
  exit 0
fi

free_after="$(df -k . | awk 'NR == 2 { print $4 }')"
echo "Freed $(human "$((free_after - free_before))")."
if (( REMOVE_ALL )); then
  echo "The dependencies are gone too: the next ./build.sh downloads and builds them again."
else
  echo "The dependencies are kept: the next ./build.sh fetches the Swift packages and compiles DeckShell."
fi
