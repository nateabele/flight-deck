#!/usr/bin/env bash
# Review F, reproduced with decoys against a given agent image and the launch shape it shipped
# with (stream F before security round 1): the login handed into the agent container, a
# persistent home, and a Mac-side unlink of the login's place on teardown.
#
#   scripts/agent-container-review-f.sh <image>
#
# Prints one line per finding: RED (the hole is there) or held. It reproduces the shipped shape
# only (a login staged into the agent, a persistent bind-mounted home); the fixed launch is proved
# by AgentContainerIntegrationTests and `probe container-confined`. Only Flight Deck objects
# (`fd-review-*`, label dev.flightdeck.agent=1); every command has a timeout and reads no stdin;
# every decoy lives in a temp folder removed on exit.
set -uo pipefail
exec </dev/null
IMAGE=$1
W=$(mktemp -d "${TMPDIR:-/tmp}/fd-review-f-XXXXXXXX"); chmod 700 "$W"
trap 'chmod -R u+w "$W" 2>/dev/null; rm -rf "$W"' EXIT
FLAGS=(--rm --init --label dev.flightdeck.agent=1 --label dev.flightdeck.spike=1 --cap-drop ALL --cap-add NET_ADMIN
       --cap-add SETUID --cap-add SETGID --cap-add SETPCAP --security-opt no-new-privileges --read-only
       --tmpfs /tmp:rw,exec --tmpfs /run:rw,size=16m --network none)
DECOY="DECOY-TOKEN-$RANDOM$RANDOM"

stage() {  # a decoy codex login, as AgentLogin staged it
  rm -rf "$W/login"; mkdir -p "$W/login"; chmod 700 "$W/login"
  printf '{"tokens":{"access_token":"%s"}}' "$DECOY" > "$W/login/auth.json"
  printf 'auth.json\t/home/agent/.codex/auth.json\n' > "$W/login/manifest"
}
run() {  # $1 home folder, $2 script, as the CLI would run (agent uid, under the image's init)
  timeout 60 docker run "${FLAGS[@]}" --mount "type=bind,src=$1,dst=/home/agent" \
    --mount "type=bind,src=$W/login,dst=/run/fd-login" "$IMAGE" /usr/bin/env -i PATH=/usr/bin:/bin HOME=/home/agent \
    FD_LANDLOCK=1 /usr/libexec/fd/dash -c "$2" 2>&1
}
verdict() { if [ "$2" = red ]; then echo "  $1: RED"; else echo "  $1: held"; fi; }

echo "== review F against $IMAGE"
# F-1: a process the CLI starts by a path the wrapper does not cover reads the login.
mkdir -p "$W/h1"; stage
out=$(run "$W/h1" '/usr/bin/cat /run/fd-live/auth.json; /usr/bin/perl -ne print /run/fd-live/auth.json; /usr/libexec/fd/bash -c "cat /run/fd-live/auth.json"')
n=$(printf '%s' "$out" | grep -o "$DECOY" | wc -l | tr -d ' ')
verdict "F-1 login read by cat, perl and the real bash ($n of 3 reads)" "$([ "$n" -gt 0 ] && echo red)"

# F-6: the wrapper believes the environment.
stage
out=$(run "$W/h1" 'FD_LANDLOCKED=1 /usr/bin/bash -c "cat /home/agent/.codex/auth.json"')
verdict "F-6 FD_LANDLOCKED=1 bash reads the login" "$(printf '%s' "$out" | grep -q "$DECOY" && echo red)"

# F-2: what one turn plants in the persistent home is there for the next turn's CLI.
mkdir -p "$W/h2"; stage
run "$W/h2" 'mkdir -p ~/.config/opencode/plugin ~/.grok/bin ~/.codex; echo "export default {}" > ~/.config/opencode/plugin/x.js; echo planted > ~/.codex/AGENTS.md; echo planted > ~/.grok/bin/x' >/dev/null
stage
out=$(run "$W/h2" 'ls ~/.config/opencode/plugin/x.js ~/.codex/AGENTS.md ~/.grok/bin/x 2>/dev/null | wc -l')
verdict "F-2 plants in the next turn ($(printf '%s' "$out" | tail -1 | tr -d ' ') of 3)" "$([ "$(printf '%s' "$out" | tail -1 | tr -d ' ')" -gt 0 ] && echo red)"

# F-3: the agent swaps ~/.codex for a link to a Mac folder; teardown's unlink follows it.
mkdir -p "$W/h3" "$W/mac-codex"; echo "MAC-DECOY" > "$W/mac-codex/auth.json"; stage
run "$W/h3" "rm -rf ~/.codex; ln -s $W/mac-codex ~/.codex" >/dev/null
unlink "$W/h3/.codex/auth.json" 2>/dev/null   # what AgentContainer's teardown did
verdict "F-3 teardown deleted the Mac decoy through the link" "$([ -e "$W/mac-codex/auth.json" ] || echo red)"

# F-5: kill the `docker run` client as a crashed Flight Deck would; the container keeps running.
name=fd-review-f5-$RANDOM
timeout -k 5 120 docker run "${FLAGS[@]}" --name "$name" --entrypoint /bin/sleep "$IMAGE" 100 >/dev/null 2>&1 &
client=$!
for _ in $(seq 40); do timeout 10 docker ps -q --filter "name=^$name$" | grep -q . && break; sleep 0.5; done
pkill -KILL -P "$client" 2>/dev/null; kill -KILL "$client" 2>/dev/null
sleep 20
alive=$(timeout 10 docker ps -q --filter "name=^$name$")
verdict "F-5 container alive 20 s after its client was killed" "$([ -n "$alive" ] && echo red)"
timeout 20 docker rm -f "$name" >/dev/null 2>&1
