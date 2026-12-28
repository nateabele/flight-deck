#!/usr/bin/env bash
# The whole way on a small project, with scripted agents: an intent, the planning rounds, tasks with
# dependencies, three workers at once, and each landing behind the project's own tests, one of which fails
# and is sent back. Usage: run.sh <fd-factory> <br>. Ends with "END TO END PASS".
set -euo pipefail
factory=$(realpath "$1"); br=$(realpath "$2"); here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d); project=$work/calc
export FD_BR=$br FD_FACTORY_STATE=$work/state FD_E2E_MEMORY=$work/memory HOME=$work/home
mkdir -p "$project/lib" "$FD_E2E_MEMORY" "$HOME"
workers=()
cleanup() {
    local status=$?
    for pid in "${workers[@]}"; do kill "$pid" 2>/dev/null || true; done
    wait || true
    if [ $status -eq 0 ]; then rm -rf "$work"; else echo "FAILED. Everything is in $work" >&2; tail -n 40 "$work"/*.log >&2; fi
}
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
json() { python3 -c "import json,sys; s=json.load(sys.stdin); print($1)"; }

cd "$project"
git init -q -b main .
cat > test.sh <<'T'
#!/bin/sh
fail=0
for f in lib/*.sh; do
    [ -e "$f" ] || continue
    name=$(basename "$f" .sh)
    [ "$(sh "$f")" = "$name" ] || { echo "FAILED: $name"; fail=1; }
done
exit $fail
T
chmod +x test.sh; touch lib/.keep
# No name for git is set: a server may have none.
git add -A; git -c user.name=t -c user.email=t@localhost commit -qm start
start=$(git rev-parse HEAD)

for n in 1 2 3; do
    "$factory" worker run --project "$project" --name "w$n" --exec "python3 $here/agent.py" > "$work/w$n.log" 2>&1 &
    workers+=($!)
done

echo "== plan"
timeout 120 "$factory" plan --project "$project" --intent "Five small shell commands" --preset featurePlan 2> "$work/plan.log"
grep -q "encode 0 is done" "$work/plan.log" || fail "the rounds did not reach encode"
[ "$(ls "$FD_FACTORY_STATE"/mailbox/archive | grep -c '^seat-')" -ge 8 ] || fail "too few planning turns"
ls -d "$FD_FACTORY_STATE"/intakes/*/runs/encode-0-encoder-correction > /dev/null || fail "the wrong change set was not corrected"

echo "== release"
"$factory" release --project "$project"
[ "$("$br" list --all --json | json 'len(s["issues"])')" = 5 ] || fail "not five tasks"
[ "$("$br" ready --json | json 'sorted(i["title"] for i in s)')" = "['add', 'mul', 'sub']" ] || fail "the wrong tasks are ready"
git show --stat --format= HEAD | grep -q "docs/plans/.*/plan.md" || fail "the plan is not committed"

echo "== swarm"
timeout 180 "$factory" swarm --project "$project" --gate ./test.sh --failure-pattern '^FAILED: (.*)$' --cap 3 --exit-when-stuck 2> "$work/swarm.log"
"$factory" status --project "$project"
status=$("$factory" status --project "$project" --json)
[ "$(json '(s["isFinished"],s["closed"],s["landed"],s["sentBack"],s["needsYou"])' <<< "$status")" = "(True, 5, 5, 1, [])" ] || fail "the end is wrong"
[ "$(json 's["cost"]["tokens"]' <<< "$status")" = 600 ] || fail "six attempts of 100 tokens each were made"
grep -q "sent back: .*(1 failed: sub)" "$work/swarm.log" || fail "the failed landing was not sent back"
[ "$(git branch --show-current)" = main ] && [ -z "$(git status --porcelain)" ] || fail "the main checkout is not clean"
./test.sh || fail "main fails its tests"
# Every commit that main moved to passes: what failed was never there.
for commit in $(git rev-list --first-parent "$start"..main); do
    git worktree add -q --detach "$work/check" "$commit"
    (cd "$work/check" && ./test.sh) || fail "main was broken at $commit"
    git worktree remove --force "$work/check"
done
[ "$(git rev-list --count --first-parent --merges "$start"..main)" = 5 ] || fail "not one merge per task"
python3 - "$FD_E2E_MEMORY" <<'P' || fail "the three first tasks did not run at the same time"
import sys
from pathlib import Path
m = Path(sys.argv[1]); at = lambda n: float((m / n).read_text())
starts = [at(f"started-{n}") for n in ["add", "mul"]]; ends = [at(f"ended-{n}") for n in ["add", "mul"]]
sys.exit(0 if max(starts) < min(ends) else 1)
P
# They end by themselves once all is done.
for pid in "${workers[@]}"; do timeout 20 tail --pid="$pid" -f /dev/null || fail "a worker is still waiting"; done
workers=()
echo "END TO END PASS"
