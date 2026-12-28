#!/usr/bin/env bash
# lab.sh — the test benches. A bench is the old and the new program side by side, each with its
# own database and mail server, sharing one clock.
#   ./lab.sh build-old           builds the image of the old program from the pinned sources
#   ./lab.sh build-new [dir]     builds the new program's image from a checkout (default: new/app)
#   ./lab.sh up <n> [old|new]    starts bench n (0, 1, 2...), both sides or one
#   NEW_DIR=/a/checkout ./lab.sh up <n> new   runs the new image on that checkout, no build needed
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
  local files=(-f compose.yml); if [ "$s" = new ] && [ -n "${NEW_DIR:-}" ]; then files+=(-f compose.checkout.yml); fi
  SIDE=$tag NEW_DIR="${NEW_DIR:-}" BENCH="$LAB/$n/$s" CLOCK="$LAB/$n/clock" docker compose "${files[@]}" -p "wz$n$s" "$@"
}
case ${1:-} in
  build-old) docker build -q -t webzash-old --build-context clock=../clock \
      --build-context cakephp="$SRC/cakephp/cakephp-2.10.24" --build-context boostcake="$SRC/slywalker/boost_cake" \
      --build-context webzash="$SRC/prashants/webzash" old ;;
  build-new) app=$(cd "${2:-new/app}" && pwd); ca=${SSL_CERT_FILE:-/root/.ccr/ca-bundle.crt}
      docker build -q --network host --build-context clock=../clock --build-context app="$app" \
        $([ -s "$ca" ] && echo --secret id=ca,src="$ca") $([ -n "${HTTPS_PROXY:-}" ] && echo --build-arg HTTPS_PROXY --build-arg NO_PROXY) \
        -t "webzash-${NEW_TAG:-new}" new ;;
  up) for s in ${3:-old new}; do side "$2" "$s" up -d --quiet-pull 2>&1 | grep -iE 'error|fail' || true; done ;;
  down) for s in old new; do side "$2" "$s" down -v -t 1 2>/dev/null || true; done ;;
  urls) for s in old new; do echo "$s $(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "wz$2$s-app-1" 2>/dev/null)"; done ;;
  *) sed -n 2,10p "$0"; exit 2 ;;
esac
