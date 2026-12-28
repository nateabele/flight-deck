#!/usr/bin/env bash
# lab.sh — the test benches. A bench is the old and the new program side by side, each with its
# own database and mail server, sharing one clock.
#   ./lab.sh build-old           builds the image of the old program from the pinned sources
#   ./lab.sh build-new [dir]     builds the new program's image (default: ./new)
#   ./lab.sh up <n> [old|new]    starts bench n (0, 1, 2...), both sides or one
#   ./lab.sh down <n>            removes it
#   ./lab.sh urls <n>            the address of each side
set -euo pipefail
cd "$(dirname "$0")"
SRC=${SRC:-/home/user}
LAB=${LAB:-/tmp/lab}
side() { # bench side compose-args...
  local n=$1 s=$2; shift 2
  local tag=${NEW_TAG:-new}; [ "$s" = old ] && tag=old
  mkdir -p "$LAB/$n/$s/mail" "$LAB/$n/clock"; [ -s "$LAB/$n/clock/now" ] || printf '\220\306\267\151\0\0\0\0' > "$LAB/$n/clock/now"; chmod 777 "$LAB/$n/$s/mail" "$LAB/$n/clock"
  SIDE=$tag BENCH="$LAB/$n/$s" CLOCK="$LAB/$n/clock" docker compose -p "wz$n$s" "$@"
}
case ${1:-} in
  build-old) docker build -q -t webzash-old --build-context clock=../clock \
      --build-context cakephp="$SRC/cakephp/cakephp-2.10.24" --build-context boostcake="$SRC/slywalker/boost_cake" \
      --build-context webzash="$SRC/prashants/webzash" old ;;
  build-new) docker build -q --network host --build-context clock=../clock -t "webzash-${NEW_TAG:-new}" "${2:-new}" ;;
  up) for s in ${3:-old new}; do side "$2" "$s" up -d --quiet-pull 2>&1 | grep -iE 'error|fail' || true; done ;;
  down) for s in old new; do side "$2" "$s" down -v -t 1 2>/dev/null || true; done ;;
  urls) for s in old new; do echo "$s $(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "wz$2$s-app-1" 2>/dev/null)"; done ;;
  *) sed -n 2,9p "$0"; exit 2 ;;
esac
