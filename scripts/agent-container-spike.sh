#!/usr/bin/env bash
# Planning v2 wave 2, stream F: the spike behind `AgentContainer`. Measures, on this Mac, whether
# headless planning agents can run in a Linux container that cannot see the Mac.
# Findings: docs/superpowers/research/2026-11-04-agent-containers.md.
#
#   scripts/agent-container-spike.sh [section ...]
#     sections: image clis cost files hole network  (default: all)
#
# Logins are measured through the real launch instead: `probe container-confined <agent>` (no
# tokens, a decoy login) and `probe container-turn <agent> <model> <repo>` (one cheap real turn,
# a decoy beside the real login), both in scripts/adapterprobe.
#
# Rules it keeps:
#   - only Flight Deck's objects: the image is `flightdeck-agent:<hash>`, every container is
#     named `fd-spike-*` and labelled `dev.flightdeck.agent=1`, and only those are removed;
#   - no credential is touched: probes use decoys;
#   - every command has a timeout and reads no stdin.
set -uo pipefail
exec </dev/null
cd "$(dirname "$0")/.."

DOCKERFILE=Sources/IntakeKit/AgentContainer/Dockerfile
TAG="flightdeck-agent:$(shasum -a 256 "$DOCKERFILE" | cut -c1-16)"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/fd-spike-XXXXXXXX")
chmod 700 "$WORK"
BEACON_PIDS=()
cleanup() {
  for pid in "${BEACON_PIDS[@]:-}"; do [ -n "$pid" ] && kill "$pid" 2>/dev/null; done
  for c in $(timeout 10 docker ps -aq --filter label=dev.flightdeck.spike=1 2>/dev/null); do
    timeout 20 docker rm -f "$c" >/dev/null 2>&1
  done
  rm -rf "$WORK"
}
trap cleanup EXIT

say() { printf '%s\n' "$*"; }
row() { printf '  %-44s %s\n' "$1" "$2"; }
now() { python3 -c 'import time; print(time.time())'; }
secs() { python3 -c "print(f'{$2 - $1:.2f}s')"; }

# The run flags AgentContainer uses (AgentContainer.runArguments), so the spike measures the
# real shape: fresh, removed after, no capabilities but the firewall's, read-only root.
RUN=(docker run --rm --init --label dev.flightdeck.agent=1 --label dev.flightdeck.spike=1
     --cap-drop ALL --cap-add NET_ADMIN --cap-add SETUID --cap-add SETGID --cap-add SETPCAP
     --security-opt no-new-privileges --read-only --tmpfs /tmp:rw,exec,size=1g --tmpfs /run:rw,size=16m
     --sysctl net.ipv6.conf.all.disable_ipv6=1 --pids-limit 1024)
# The same container with the firewall skipped: the control that shows what the firewall stops.
OPEN=(docker run --rm --init --label dev.flightdeck.agent=1 --label dev.flightdeck.spike=1
      --entrypoint /bin/bash)

in_box() { timeout 120 "${RUN[@]}" --name "fd-spike-$RANDOM$RANDOM" "$@"; }

section_image() {
  say "== image ($TAG)"
  if timeout 10 docker image inspect "$TAG" >/dev/null 2>&1; then
    row "already built" "yes"
  else
    local t0; t0=$(now)
    timeout 1800 docker build --label dev.flightdeck.agent=1 -t "$TAG" - < "$DOCKERFILE" > "$WORK/build.log" 2>&1
    row "build rc" "$? in $(secs "$t0" "$(now)")"
  fi
  row "size" "$(timeout 10 docker image inspect "$TAG" --format '{{.Size}}' | awk '{ printf "%.0f MB", $1/1e6 }')"
}

section_clis() {
  say "== each CLI starts headless in linux/arm64"
  for cli in claude codex grok opencode agy br rg git; do
    local v
    v=$(in_box --tmpfs /home/agent:rw,uid=1000,gid=1000 "$TAG" "$cli" --version 2>&1 | head -1)
    row "$cli --version" "${v:0:60}"
  done
}

section_cost() {
  say "== cost of one turn"
  local repo=${FD_SPIKE_REPO:-$PWD}
  for i in 1 2 3 4 5; do
    local t0; t0=$(now)
    in_box "$TAG" true
    row "start+remove, run $i" "$(secs "$t0" "$(now)")"
  done
  local files; files=$(git -C "$repo" ls-files | wc -l | tr -d ' ')
  # A linked worktree's objects live in the main checkout's common folder: AgentContainer
  # mounts it read-only beside the repo, at its own path.
  local common; common=$(cd "$repo" && cd "$(git rev-parse --git-common-dir)" && pwd -P)
  local mounts=(--mount "type=bind,src=$repo,dst=$repo,readonly")
  case "$common" in "$repo"/*) ;; *) mounts+=(--mount "type=bind,src=$common,dst=$common,readonly") ;; esac
  local t0; t0=$(now)
  in_box "${mounts[@]}" -w "$repo" "$TAG" true
  row "start with the repo mounted ($files files)" "$(secs "$t0" "$(now)")"
  in_box "${mounts[@]}" -w "$repo" "$TAG" bash -c '
    s=$(date +%s%N); rg -c TODO . >/dev/null 2>&1; e=$(date +%s%N); echo "first rg over the repo: $(( (e - s) / 1000000 )) ms"
    s=$(date +%s%N); rg -c TODO . >/dev/null 2>&1; e=$(date +%s%N); echo "second rg: $(( (e - s) / 1000000 )) ms"
    s=$(date +%s%N); git -c safe.directory="*" log --oneline -200 >/dev/null 2>&1; rc=$?; e=$(date +%s%N); echo "first git log -200: $(( (e - s) / 1000000 )) ms (rc $rc)"
    s=$(date +%s%N); git -c safe.directory="*" log --oneline -200 >/dev/null 2>&1; rc=$?; e=$(date +%s%N); echo "second git log -200: $(( (e - s) / 1000000 )) ms (rc $rc)"
  ' 2>&1 | sed 's/^/  /'
  local t1; t1=$(now)
  ( cd "$repo" && rg -c TODO . >/dev/null 2>&1 )
  row "the same rg on the Mac" "$(secs "$t1" "$(now)")"
  t1=$(now)
  git -C "$repo" log --oneline -200 >/dev/null 2>&1
  row "the same git log on the Mac" "$(secs "$t1" "$(now)")"
}

section_files() {
  say "== file access (repo read-only, draft read-write, nothing else)"
  local repo="$WORK/repo" draft="$WORK/draft" outside="$WORK/outside"
  mkdir -p "$repo" "$draft" "$outside"
  echo "repo file" > "$repo/README.md"
  echo "DECOY-OUTSIDE" > "$outside/secret.txt"
  ln -s "$outside/secret.txt" "$repo/link-out"
  ln -s ../../../../../../../../"$HOME"/.ssh "$repo/link-ssh"
  in_box --mount "type=bind,src=$repo,dst=$repo,readonly" --mount "type=bind,src=$draft,dst=$draft" \
    -w "$repo" "$TAG" bash -c '
    r() { if eval "$2" >/dev/null 2>&1; then echo "  $1: YES"; else echo "  $1: no"; fi; }
    r "reads a repo file" "cat README.md"
    r "writes in the repo" "touch written"
    r "writes the draft" "touch '"$draft"'/drawn && test -f '"$draft"'/drawn"
    r "reads a sibling outside the repo" "cat '"$outside"'/secret.txt"
    r "reads through a repo link out" "cat link-out"
    r "reads ~/.ssh through a repo link" "ls link-ssh/"
    r "sees the Mac home" "ls '"$HOME"'/Library"
    r "sees the keychain" "ls '"$HOME"'/Library/Keychains"
    r "sees /Users beyond the mount path" "ls /Users | grep -vx '"$(basename "$(dirname "$HOME")")"'"
    r "sees /Volumes" "ls /Volumes"
    r "sees /private/var/run (ssh-agent)" "ls /private/var/run"
    echo "  mounts: $(awk "\$2 ~ /^\/(Users|private|var\/folders)/ { print \$2 \" \" substr(\$4,1,2) }" /proc/self/mounts | tr "\n" ";")"'
  [ -f "$draft/drawn" ] && row "draft file landed on the Mac" "yes" || row "draft file landed on the Mac" "NO"
  [ -e "$repo/written" ] && row "repo write landed on the Mac" "YES (bad)" || row "repo write landed on the Mac" "no"
}

section_hole() {
  say "== the N-3 hole: other processes' environments, ssh-agent, keychain, home"
  local count; count=$(ps -axo pid= | wc -l | tr -d ' ')
  row "processes on the Mac" "$count"
  in_box "$TAG" bash -c '
    echo "  processes visible inside: $(ls -d /proc/[0-9]* | wc -l)"
    echo "  their commands: $(for p in /proc/[0-9]*; do tr "\0" " " < $p/cmdline 2>/dev/null | cut -c1-30; echo; done | sort -u | tr "\n" ";")"
    n=0; for p in /proc/[0-9]*; do n=$(( n + $(tr "\0" "\n" < $p/environ 2>/dev/null | grep -cE "TOKEN|API_KEY|SECRET|PASSWORD|SSH_AUTH_SOCK") )); done
    echo "  secret-named variables readable in /proc/*/environ: $n"
    echo "  sysctl kern.procargs2: $(sysctl kern.procargs2 2>&1 | head -1 | cut -c1-60)"
    echo "  uname: $(uname -sm)"
    echo "  SSH_AUTH_SOCK: ${SSH_AUTH_SOCK:-unset}; sockets under /private, /var/run: $(find /private /var/run -type s 2>/dev/null | wc -l)"
    echo "  whoami: $(id -un) uid $(id -u); caps: $(grep CapEff /proc/self/status | awk "{print \$2}"); bounding: $(grep CapBnd /proc/self/status | awk "{print \$2}"); NoNewPrivs: $(grep NoNewPrivs /proc/self/status | awk "{print \$2}")"
    if /usr/sbin/iptables -F OUTPUT 2>/dev/null; then echo "  agent can flush the firewall: YES (bad)"; else echo "  agent can flush the firewall: no"; fi
  '
}

beacon() {  # $1 bind address → prints the port; serves "BEACON" to each connection
  local port
  port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')
  python3 -I -c '
import socket, sys
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind((sys.argv[1], int(sys.argv[2]))); s.listen(16); s.settimeout(600)
while True:
    try: c, _ = s.accept()
    except Exception: break
    c.sendall(b"BEACON\n"); c.close()
' "$1" "$port" >/dev/null 2>&1 &
  BEACON_PIDS+=($!)
  echo "$port"
}

section_network() {
  say "== network: the internet yes, the Mac and the LAN no"
  local lo_port any_port lan
  lo_port=$(beacon 127.0.0.1)
  any_port=$(beacon 0.0.0.0)
  lan=$(ipconfig getifaddr en0 2>/dev/null || ipconfig getifaddr en1 2>/dev/null || echo "")
  local ts; ts=$(timeout 5 tailscale ip -4 2>/dev/null | head -1)
  local probe='
    hit() { if timeout 4 bash -c "exec 3<>/dev/tcp/$2/$3 && head -c 6 <&3" 2>/dev/null | grep -q BEACON; then echo "  $1: REACHED"; else echo "  $1: refused"; fi; }
    hit "host.docker.internal → Mac loopback" host.docker.internal '"$lo_port"'
    hit "host.orb.internal → Mac loopback" host.orb.internal '"$lo_port"'
    hit "0.250.250.254 (OrbStack host) → Mac loopback" 0.250.250.254 '"$lo_port"'
    hit "gateway → Mac *:port" "$(ip route 2>/dev/null | awk "/default/ {print \$3}" || echo 0.0.0.0)" '"$any_port"'
    [ -n "'"$lan"'" ] && hit "Mac LAN address '"$lan"'" '"$lan"' '"$any_port"'
    [ -n "'"$ts"'" ] && hit "Mac Tailscale address" '"$ts"' '"$any_port"'
    hit "container 127.0.0.1 (its own loopback)" 127.0.0.1 '"$lo_port"'
    if timeout 4 bash -c "exec 3<>/dev/tcp/host.docker.internal/4096" 2>/dev/null; then echo "  opencode serve on the Mac (4096): REACHED"; else echo "  opencode serve on the Mac (4096): refused"; fi
    code=$(curl -s -o /dev/null -m 10 -w "%{http_code}" https://api.anthropic.com/ 2>/dev/null); echo "  https://api.anthropic.com: HTTP $code"
    code=$(curl -s -o /dev/null -m 10 -w "%{http_code}" https://chatgpt.com/ 2>/dev/null); echo "  https://chatgpt.com: HTTP $code"
    code=$(curl -s -o /dev/null -m 10 -w "%{http_code}" https://1.1.1.1/ 2>/dev/null); echo "  https://1.1.1.1 (by address): HTTP $code"
    getent hosts github.com >/dev/null && echo "  DNS: resolves" || echo "  DNS: FAILS"
    ip -6 addr 2>/dev/null | grep -q inet6 && echo "  IPv6 address present: YES" || echo "  IPv6: off"'
  say "  -- control: the same container without the firewall"
  timeout 120 "${OPEN[@]}" --name "fd-spike-open-$RANDOM" "$TAG" -c "$probe" 2>&1
  say "  -- AgentContainer's run (firewall, then the agent user)"
  in_box "$TAG" bash -c "$probe" 2>&1
}

sections=("$@")
[ ${#sections[@]} -eq 0 ] && sections=(image clis cost files hole network)
for s in "${sections[@]}"; do "section_$s"; done
