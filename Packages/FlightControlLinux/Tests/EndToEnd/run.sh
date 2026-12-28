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

echo "== a task that is sent back keeps its lane"
# One task at a time, two workers, and two tasks that need nothing. While the first is landing, the second
# one is worked on: not in the first one's lane, which the first gets back when its tests fail.
project=$work/one; mkdir -p "$project/lib"; cd "$project"
git init -q -b main .; sed '2i sleep 4' ../calc/test.sh > test.sh; chmod +x test.sh; touch lib/.keep
git add -A; git -c user.name=t -c user.email=t@localhost commit -qm start
"$br" init > /dev/null 2>&1
"$br" create --title sub --priority 1 > /dev/null; "$br" create --title mul --priority 2 > /dev/null
git add -A; git -c user.name=t -c user.email=t@localhost commit -qm tasks
export FD_FACTORY_STATE=$work/state-one FD_E2E_MEMORY=$work/memory-one; mkdir -p "$FD_E2E_MEMORY"
for n in 1 2; do
    "$factory" worker run --project "$project" --name "v$n" --exec "python3 $here/agent.py" > "$work/v$n.log" 2>&1 &
    workers+=($!)
done
timeout 180 "$factory" swarm --project "$project" --gate ./test.sh --failure-pattern '^FAILED: (.*)$' --cap 1 --exit-when-stuck 2> "$work/one.log"
line() { grep -nE "$1" "$work/one.log" | sed -n "${2:-1}p" | cut -d: -f1; }
[ "$(line ' took .* mul$')" -lt "$(line 'sent back: ')" ] || fail "a worker waited for a landing that was not its own"
[ "$(line ' took .* sub$' 2)" -gt "$(line 'sent back: ')" ] || fail "the task that was sent back was not taken again"
python3 - "$FD_FACTORY_STATE/mailbox/archive" <<'P' || fail "two tasks shared a folder"
import json, sys
from pathlib import Path
jobs = [json.loads(p.read_text()) for p in Path(sys.argv[1]).glob("*.json")]
folders = {t: {j["worktree"] for j in jobs if j["title"] == t} for t in ["sub", "mul"]}
sys.exit(0 if len(folders["sub"]) == len(folders["mul"]) == 1 and not folders["sub"] & folders["mul"] else 1)
P
for pid in "${workers[@]}"; do timeout 20 tail --pid="$pid" -f /dev/null || fail "a worker is still waiting"; done
workers=()

echo "== a task that is filed after all the others landed"
project=$work/late; mkdir -p "$project/lib"; cd "$project"
git init -q -b main .; cp ../calc/test.sh .; touch lib/.keep
git add -A; git -c user.name=t -c user.email=t@localhost commit -qm start
"$br" init > /dev/null 2>&1
"$br" create --title mul > /dev/null
export FD_FACTORY_STATE=$work/state-late FD_E2E_MEMORY=$work/memory-late; mkdir -p "$FD_E2E_MEMORY"
"$factory" worker run --project "$project" --name late --exec "python3 $here/agent.py" > "$work/late-worker.log" 2>&1 &
workers+=($!)
"$factory" swarm --project "$project" --gate ./test.sh --cap 2 --stay 2> "$work/late.log" &
swarm=$!; workers+=($swarm)
said() { for _ in $(seq "$2"); do grep -qE "$1" "$work/late.log" && return 0; sleep 1; done; return 1; }
said ' landed .* mul$' 60 || fail "the first task did not land"
sleep 5
"$br" create --title add > /dev/null
said ' took .* add$' 20 || fail "a task that was filed later was not handed out"
said ' landed .* add$' 60 || fail "a task that was filed later did not land"
kill "$swarm"; wait "$swarm" || true
echo "END TO END PASS"
