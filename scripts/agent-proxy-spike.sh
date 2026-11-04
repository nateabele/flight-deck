#!/usr/bin/env bash
# Planning v2 wave 2, stream F, security round 1 (review F-1): can each CLI work with a
# placeholder login, on an internal-only network, through a Flight Deck proxy that holds the
# real token and sets the auth header on the way out? One cheap real turn per CLI.
#
#   scripts/agent-proxy-spike.sh <agent-image> <proxy-image> [claude|codex|grok|opencode ...]
#
# Rules it keeps: only Flight Deck objects (`fd-spike-*`, label dev.flightdeck.agent=1); every
# command has a timeout and reads no stdin; the real token goes from where its CLI keeps it into
# a 0700 folder mounted into the proxy alone, is never printed, and the folder is removed on
# exit; nothing token-shaped is printed from any output.
set -uo pipefail
exec </dev/null
AGENT_IMAGE=$1 PROXY_IMAGE=$2; shift 2
WORK=$(mktemp -d "${TMPDIR:-/tmp}/fd-proxy-spike-XXXXXXXX"); chmod 700 "$WORK"
NET=fd-spike-net-$RANDOM
L=(--label dev.flightdeck.agent=1 --label dev.flightdeck.spike=1)
cleanup() {
  timeout 20 docker rm -f fd-spike-proxy fd-spike-agent >/dev/null 2>&1
  timeout 20 docker network rm "$NET" >/dev/null 2>&1
  rm -rf "$WORK"
}
trap cleanup EXIT
redact() { sed -E 's/[A-Za-z0-9_.+\/=-]{24,}/[redacted]/g'; }

timeout 20 docker network create --internal "${L[@]}" "$NET" >/dev/null || exit 1

# A per-run CA and a certificate for `fd-proxy`, for CLIs that insist on HTTPS (codex). The CA's
# key never leaves this folder and is deleted on exit; the agent gets the CA certificate only.
CA="$WORK/ca"; mkdir -p "$CA"
timeout 30 openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=Flight Deck agent proxy CA" \
  -keyout "$CA/ca.key" -out "$CA/ca.pem" -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign >/dev/null 2>&1
timeout 30 openssl req -newkey rsa:2048 -nodes -subj "/CN=fd-proxy" -keyout "$CA/proxy.key" -out "$CA/proxy.csr" >/dev/null 2>&1
printf 'subjectAltName=DNS:fd-proxy\nbasicConstraints=CA:FALSE\nextendedKeyUsage=serverAuth\n' > "$CA/ext"
timeout 30 openssl x509 -req -in "$CA/proxy.csr" -CA "$CA/ca.pem" -CAkey "$CA/ca.key" -CAcreateserial -days 1 \
  -extfile "$CA/ext" -out "$CA/proxy.pem" >/dev/null 2>&1
rm -f "$CA/ca.key" "$CA/proxy.csr"

# Writes $WORK/<agent>/{token,seed/...}; prints the agent's env and argv extras.
stage() {
  local d="$WORK/$1"; mkdir -p "$d/seed"; chmod 700 "$d"
  case "$1" in
    claude)
      local svc="Claude Code-credentials"
      [ -n "${CLAUDE_CONFIG_DIR:-}" ] && svc="$svc-$(printf %s "$CLAUDE_CONFIG_DIR" | shasum -a 256 | cut -c1-8)"
      timeout 10 security find-generic-password -s "$svc" -w 2>/dev/null | python3 -I -c '
import json, sys, os
o = json.load(sys.stdin)["claudeAiOauth"]; d = sys.argv[1]
open(os.path.join(d, "token"), "w").write(o["accessToken"])
keep = {k: o[k] for k in ("scopes", "subscriptionType", "rateLimitTier") if k in o}
keep.update(accessToken="fd-placeholder", expiresAt=4102444800000)
os.makedirs(os.path.join(d, "seed/.claude"), exist_ok=True)
open(os.path.join(d, "seed/.claude/.credentials.json"), "w").write(json.dumps({"claudeAiOauth": keep}))' "$d" ;;
    codex)
      python3 -I -c '
import json, sys, os, base64
a = json.load(open(os.path.expanduser("~/.codex/auth.json"))); t = a["tokens"]; d = sys.argv[1]
open(os.path.join(d, "token"), "w").write(t["access_token"])
def claims(jwt):
    p = jwt.split(".")[1]; p += "=" * (-len(p) % 4); return json.loads(base64.urlsafe_b64decode(p))
def fake(c):
    enc = lambda o: base64.urlsafe_b64encode(json.dumps(o).encode()).decode().rstrip("=")
    return enc({"alg": "none", "typ": "JWT"}) + "." + enc(c) + ".fd-placeholder"
auth = claims(t["id_token"]).get("https://api.openai.com/auth", {})
keep = {k: auth[k] for k in ("chatgpt_account_id", "chatgpt_plan_type", "chatgpt_user_id") if k in auth}
c = {"exp": 4102444800, "https://api.openai.com/auth": keep}
os.makedirs(os.path.join(d, "seed/.codex"), exist_ok=True)
json.dump({"auth_mode": "chatgpt", "OPENAI_API_KEY": None, "last_refresh": "2099-01-01T00:00:00Z",
           "tokens": {"access_token": fake(c), "id_token": fake(c), "refresh_token": "", "account_id": t.get("account_id")}},
          open(os.path.join(d, "seed/.codex/auth.json"), "w"))' "$d" ;;
    grok)
      python3 -I -c '
import json, sys, os
a = json.load(open(os.path.expanduser("~/.grok/auth.json"))); d = sys.argv[1]
name, entry = next(iter(a.items()))
open(os.path.join(d, "token"), "w").write(entry["key"])
keep = {k: v for k, v in entry.items() if k not in ("key", "refresh_token")}
keep.update(key="fd-placeholder", expires_at="2099-01-01T00:00:00.000000Z")
os.makedirs(os.path.join(d, "seed/.grok"), exist_ok=True)
json.dump({name: keep}, open(os.path.join(d, "seed/.grok/auth.json"), "w"))' "$d" ;;
    opencode) : > "$d/token" ;;
  esac
  chmod 600 "$d/token"
}

upstream() { case "$1" in claude) echo api.anthropic.com ;; codex) echo chatgpt.com ;; grok) echo cli-chat-proxy.grok.com ;; opencode) echo opencode.ai ;; esac; }

run_one() {
  local agent=$1 d="$WORK/$1" up; up=$(upstream "$1")
  stage "$agent" || { echo "== $agent: could not stage"; return; }
  timeout 20 docker rm -f fd-spike-proxy fd-spike-agent >/dev/null 2>&1
  # The proxy: real token on its own tmpfs, auth header set on the way out, no access log.
  timeout 60 docker run -d --name fd-spike-proxy "${L[@]}" --read-only --tmpfs /tmp --tmpfs /run \
    --mount "type=bind,src=$d,dst=/run/fd-login" --mount "type=bind,src=$CA,dst=/run/fd-tls,readonly" -e UPSTREAM="$up" -e AGENT="$agent" -e ONLY="${SPIKE_ONLY:-^/}" \
    --entrypoint /bin/sh "$PROXY_IMAGE" -c '
      t=$(cat /run/fd-login/token); rm -f /run/fd-login/token
      if [ -n "$t" ]; then auth="proxy_set_header Authorization \"Bearer $t\";"; else auth=""; fi
      ns=$(awk "\$1==\"nameserver\"{print \$2; exit}" /etc/resolv.conf)
      cat > /tmp/nginx.conf <<CONF
worker_processes 1; pid /tmp/nginx.pid; error_log /dev/stderr error;
events {}
http {
  log_format paths "PATH \$request_method \$uri \$status"; access_log /dev/stderr paths; client_body_temp_path /tmp/cb; proxy_temp_path /tmp/pt; fastcgi_temp_path /tmp/f;
  uwsgi_temp_path /tmp/u; scgi_temp_path /tmp/s; resolver $ns ipv6=off;
  map \$http_upgrade \$conn { default upgrade; "" close; }
  server {
    listen 8080;
    listen 8443 ssl; ssl_certificate /run/fd-tls/proxy.pem; ssl_certificate_key /run/fd-tls/proxy.key;
    # SPIKE_ONLY: pass only the paths matching this regex (403 for the rest), to find which a turn needs.
    location / { return 403; }
    location ~ "$ONLY" {
      set \$up $UPSTREAM;
      proxy_pass https://\$up;
      proxy_ssl_server_name on; proxy_ssl_name $UPSTREAM; proxy_ssl_verify on; proxy_ssl_verify_depth 4;
      proxy_ssl_trusted_certificate /etc/ssl/certs/ca-certificates.crt;
      proxy_http_version 1.1; proxy_set_header Host $UPSTREAM;
      $auth
      proxy_set_header Upgrade \$http_upgrade; proxy_set_header Connection \$conn;
      proxy_buffering off; proxy_request_buffering off; proxy_read_timeout 3600s;
    }
  }
}
CONF
      unset t auth; exec /usr/sbin/nginx -c /tmp/nginx.conf -g "daemon off;"' >/dev/null || { echo "== $agent: proxy did not start"; return; }
  timeout 20 docker network connect --alias fd-proxy "$NET" fd-spike-proxy || return
  local env=(-e HOME=/home/agent -e TMPDIR=/tmp) cmd
  case "$agent" in
    claude) env+=(-e ANTHROPIC_BASE_URL=http://fd-proxy:8080 -e CLAUDE_CONFIG_DIR=/home/agent/.claude -e DISABLE_TELEMETRY=1 -e DISABLE_ERROR_REPORTING=1 -e CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1)
            cmd='claude -p "Reply with the single word ok" --model haiku --output-format json' ;;
    codex) env+=(-e CODEX_HOME=/home/agent/.codex -e SSL_CERT_FILE=/tmp/fd-ca-bundle.pem)
           cmd='cat /etc/ssl/certs/ca-certificates.crt /run/fd-tls/ca.pem > /tmp/fd-ca-bundle.pem; codex exec --json -m gpt-6-luna --skip-git-repo-check -s danger-full-access -c chatgpt_base_url="https://fd-proxy:8443/backend-api/" "Reply with the single word ok"' ;;
    grok) env+=(-e GROK_HOME=/home/agent/.grok -e GROK_CLI_CHAT_PROXY_BASE_URL=http://fd-proxy:8080/v1)
          cmd='grok -p "Reply with the single word ok" -m grok-4.7 --output-format json' ;;
    opencode) env+=(-e OPENCODE_DISABLE_MODELS_FETCH=1 -e OPENCODE_DISABLE_DEFAULT_PLUGINS=1 -e OPENCODE_DISABLE_AUTOUPDATE=1 -e OPENCODE_DISABLE_LSP_DOWNLOAD=1 -e OPENCODE_DISABLE_SHARE=1 -e OPENCODE_CONFIG_CONTENT='{"provider":{"opencode":{"options":{"baseURL":"http://fd-proxy:8080/zen/v1"}}}}')
              cmd='opencode run --print-logs --log-level INFO -m opencode/big-pickle "Reply with the single word ok"' ;;
  esac
  local s; s=$(date +%s)
  local out
  out=$(timeout -k 10 120 docker run --rm --name fd-spike-agent "${L[@]}" --network "$NET" --user 1000:1000 --tmpfs /home/agent:uid=1000,gid=1000 --tmpfs /tmp \
    --mount "type=bind,src=$d/seed,dst=/run/fd-seed,readonly" --mount "type=bind,src=$CA/ca.pem,dst=/run/fd-tls/ca.pem,readonly" "${env[@]}" --entrypoint /bin/bash "$AGENT_IMAGE" -c '
      cp -a /run/fd-seed/. /home/agent/ 2>/dev/null; cd /tmp
      curl -s -o /dev/null -m 8 -w "direct internet: %{http_code}\n" https://1.1.1.1/
      '"$cmd" 2>&1)
  echo "== $agent via $up: $(( $(date +%s) - s ))s"
  printf '%s\n' "$out" | grep -E 'direct internet' | head -1
  if printf '%s' "$out" | grep -Eiq '"(result|text|response)"[^}]*\bok\b|agent_message[^}]*\bok\b|^ok$'; then echo "  answered: yes"
  else echo "  answered: NO"; printf '%s\n' "$out" | tail -c ${SPIKE_TAIL:-400} | tr -s '[:space:]' ' ' | redact; echo; fi
  # Paths only (method, path, status; never a query, header or body), long ids folded to <id>.
  echo "  paths:"
  timeout 10 docker logs fd-spike-proxy 2>&1 | grep '^PATH ' \
    | sed -E 's/[0-9a-fA-F-]{32,}/<id>/g; s/[A-Za-z0-9_-]{24,}/<id>/g' | sort | uniq -c | sed 's/^/    /'
}

for agent in "${@:-claude codex grok opencode}"; do run_one "$agent"; done
