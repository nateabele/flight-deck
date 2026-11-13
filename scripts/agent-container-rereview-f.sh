#!/usr/bin/env bash
# Re-review F (security round 2), reproduced with decoys against a given agent image in the launch
# shape it shipped with (security round 1): the proxy on Docker's default bridge, forwarding every
# path, and a watchdog that forks.
#
#   scripts/agent-container-rereview-f.sh <image>
#
# Prints RED (the hole is there) or held per finding. The upstream is httpbin.org, which echoes the
# request it got, and the token is a decoy. Only Flight Deck objects (`fd-rereview-*`, label
# dev.flightdeck.agent=1); every command has a timeout and reads no stdin; the decoy folder is
# removed on exit. The fixed launch is proved by AgentContainerIntegrationTests.
set -uo pipefail
exec </dev/null
IMAGE=$1
W=$(mktemp -d "${TMPDIR:-/tmp}/fd-rereview-f-XXXXXXXX"); chmod 700 "$W"
NET=fd-rereview-net-$RANDOM PROXY=fd-rereview-proxy-$RANDOM
DECOY="DECOYTOKEN-rereview-$RANDOM"
L=(--label dev.flightdeck.agent=1 --label dev.flightdeck.spike=1)
C=(--cap-drop ALL --cap-add NET_ADMIN --cap-add SETUID --cap-add SETGID --cap-add SETPCAP --cap-add KILL
   --security-opt no-new-privileges --read-only --tmpfs /tmp:rw,exec --tmpfs /run:rw,size=16m)
cleanup() {
  timeout 30 docker rm -f "$PROXY" fd-rereview-agent fd-rereview-bridge >/dev/null 2>&1
  timeout 20 docker network rm "$NET" >/dev/null 2>&1
  rm -rf "$W"
}
trap cleanup EXIT
verdict() { if [ "$2" = red ]; then echo "  $1: RED"; else echo "  $1: held"; fi; }

echo "== re-review F against $IMAGE"
mkdir -p "$W/login" "$W/tls" "$W/hb"; chmod 700 "$W/login"
printf '%s' "$DECOY" > "$W/login/token"; echo 'httpbin.org bearer' > "$W/login/upstream"; touch "$W/hb/beat"
( while [ -d "$W/hb" ]; do touch "$W/hb/beat" 2>/dev/null; sleep 3; done ) &
timeout 20 docker network create --internal "${L[@]}" "$NET" >/dev/null
timeout 60 docker run -d --rm --init --name "$PROXY" "${L[@]}" "${C[@]}" --cap-add CHOWN --network bridge \
  --entrypoint /opt/fd/bin/fd-proxy-init --mount "type=bind,src=$W/login,dst=/run/fd-login" \
  --mount "type=bind,src=$W/tls,dst=/run/fd-tls" --mount "type=bind,src=$W/hb,dst=/run/fd-heartbeat,readonly" "$IMAGE" >/dev/null
timeout 20 docker network connect --alias fd-proxy "$NET" "$PROXY"
for _ in $(seq 60); do [ -f "$W/tls/ca.pem" ] && break; sleep 0.5; done

# NEW-1: a plain container on the default bridge uses the proxy, and so the login.
ip=$(timeout 10 docker inspect -f '{{.NetworkSettings.Networks.bridge.IPAddress}}' "$PROXY")
out=$(timeout 60 docker run --rm --name fd-rereview-bridge "${L[@]}" --network bridge --entrypoint /usr/bin/curl "$IMAGE" \
  -s -m 20 "http://$ip:8080/headers" 2>&1)
verdict "NEW-1 a container on the default bridge got its request out with the login" \
  "$(printf '%s' "$out" | grep -q "$DECOY" && echo red)"

# NEW-2: any path on the API host goes out with the login (here the codex cloud-task path).
out=$(timeout 60 docker run --rm --name fd-rereview-agent "${L[@]}" --network "$NET" --entrypoint /usr/bin/curl "$IMAGE" \
  -s -m 20 "http://fd-proxy:8080/anything/backend-api/wham/tasks" 2>&1)
verdict "NEW-2 /backend-api/wham/tasks forwarded with the login" "$(printf '%s' "$out" | grep -q "$DECOY" && echo red)"

# F-5: the agent uses up the container's pids; the watchdog dies; the container outlives the heartbeat.
mkdir -p "$W/hb2"; touch "$W/hb2/beat"
timeout 60 docker run -d --rm --init --name fd-rereview-agent "${L[@]}" "${C[@]}" --network none --pids-limit 2048 \
  -e FD_NO_PROXY=1 --mount "type=bind,src=$W/hb2,dst=/run/fd-heartbeat,readonly" "$IMAGE" \
  perl -e 'my @k; for (1..5000) { my $p = fork; last unless defined $p; if ($p == 0) { sleep 600; exit } push @k, $p } sleep 600' >/dev/null
( for _ in $(seq 30); do touch "$W/hb2/beat"; sleep 3; done ) &
beater=$!
sleep 90
kill "$beater" 2>/dev/null
rm -f "$W/hb2/beat"
sleep 60
alive=$(timeout 10 docker ps -q --filter name=^fd-rereview-agent$)
verdict "F-5 container alive 60 s after its heartbeat stopped, its watchdog starved of pids" "$([ -n "$alive" ] && echo red)"
