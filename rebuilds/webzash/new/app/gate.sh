#!/usr/bin/env bash
# The check before every commit: syntax, unit tests, and the old program's answers against the new.
#
#   BENCH=1 ./gate.sh                          the core sessions
#   BENCH=1 ./gate.sh settings entries         and the open sessions whose name or path has these words
#   BENCH=1 ./gate.sh --all                    every session there is (minutes)
#   BENCH=1 ./gate.sh --all --reached          and write what matches now into matched.txt
#
# It fails when a page listed in matched.txt differs from the old program anywhere. Pages that are not
# listed yet are counted but do not fail it. FLIGHT_DECK is the checkout with the lab (/home/user/flight-deck).
set -euo pipefail
cd "$(dirname "$0")"
bench=${BENCH:-0}; deck=${FLIGHT_DECK:-/home/user/flight-deck}; app=wz${bench}new-app-1; here=$PWD
all='' reached='' words=()
for a in "$@"; do case $a in --all) all=1 ;; --reached) reached=1 ;; *) words+=("$a") ;; esac; done

running() { docker inspect -f '{{range .Mounts}}{{if eq .Destination "/app"}}{{.Source}}{{end}}{{end}}' "$app" 2>/dev/null || true; }
if [ "$(running)" != "$here" ]; then
    echo "bench $bench: starting this checkout"
    (cd "$deck/rebuilds/webzash" && NEW_DIR=$here ./lab.sh up "$bench") > "/tmp/gate-$bench.log" 2>&1 || { tail -20 "/tmp/gate-$bench.log"; exit 1; }
fi

echo "== syntax"
{ git diff --name-only --diff-filter=d HEAD -- '*.php'; git ls-files --others --exclude-standard -- '*.php'; git diff-tree --no-commit-id --name-only --diff-filter=d -r --root HEAD -- '*.php'; } | sort -u |
    docker exec -i -w /app "$app" sh -c 'bad=0; while read -r f; do [ ! -f "$f" ] || php -l "$f" > /tmp/lint 2>&1 || { cat /tmp/lint; bad=1; }; done; exit $bad'

echo "== unit tests"
docker exec -w /app "$app" php /opt/webzash/vendor/bin/phpunit --no-progress | tail -n +6

echo "== old and new"
python3 bin/gate-sessions "$deck" "$bench" "${all:-0}" "${reached:-0}" "${words[@]}"
