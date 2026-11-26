#!/usr/bin/env bash
# Can agy (Antigravity CLI) answer from a container on an internal-only network, with a placeholder
# login, through a proxy that holds the real token? agy has no base-URL setting, so the proxy takes
# Google's own hostnames on the internal network (docker aliases) with a per-run CA's certificate,
# and agy trusts that CA through SSL_CERT_FILE.
#
#   agy-proxy-spike.sh <image> [model]
#
# Env: SPIKE_ONLY (regex of paths to pass, default all), SPIKE_AUTH_HOSTS (hosts the token goes to),
# SPIKE_HOSTS (aliases), SPIKE_TOKEN_FORMAT (json|keyring), SPIKE_PROMPT.
set -uo pipefail
exec </dev/null
IMAGE=$1; MODEL=${2:-gemini-3.8-flash-low}
HOSTS=${SPIKE_HOSTS:-"daily-cloudcode-pa.googleapis.com cloudcode-pa.googleapis.com www.googleapis.com oauth2.googleapis.com play.googleapis.com"}
AUTH_HOSTS=${SPIKE_AUTH_HOSTS:-"daily-cloudcode-pa.googleapis.com cloudcode-pa.googleapis.com"}
WORK=$(mktemp -d "${TMPDIR:-/tmp}/fd-agy-spike-XXXXXXXX"); chmod 700 "$WORK"
NET=fd-spike-net-$RANDOM
L=(--label dev.flightdeck.agent=1 --label dev.flightdeck.spike=1)
cleanup() {
  timeout 20 docker rm -f fd-spike-proxy fd-spike-agent >/dev/null 2>&1
  timeout 20 docker network rm "$NET" >/dev/null 2>&1
  rm -rf "$WORK"
}
trap cleanup EXIT
redact() { sed -E 's/ya29\.[A-Za-z0-9_.-]+/[redacted]/g; s/[A-Za-z0-9_.+\/=-]{48,}/[redacted]/g'; }

timeout 20 docker network create --internal "${L[@]}" "$NET" >/dev/null || exit 1

CA="$WORK/ca"; mkdir -p "$CA"
timeout 30 openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=Flight Deck agent proxy CA" \
  -keyout "$CA/ca.key" -out "$CA/ca.pem" -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign >/dev/null 2>&1
timeout 30 openssl req -newkey rsa:2048 -nodes -subj "/CN=fd-proxy" -keyout "$CA/proxy.key" -out "$CA/proxy.csr" >/dev/null 2>&1
san="DNS:fd-proxy"; for h in $HOSTS; do san="$san,DNS:$h"; done
printf 'subjectAltName=%s\nbasicConstraints=CA:FALSE\nextendedKeyUsage=serverAuth\n' "$san" > "$CA/ext"
timeout 30 openssl x509 -req -in "$CA/proxy.csr" -CA "$CA/ca.pem" -CAkey "$CA/ca.key" -CAcreateserial -days 1 \
  -extfile "$CA/ext" -out "$CA/proxy.pem" >/dev/null 2>&1
rm -f "$CA/ca.key" "$CA/proxy.csr"

# The real token from the Mac's keychain to the proxy only; a placeholder of the same shape for agy.
d="$WORK/login"; mkdir -p "$d/seed/.gemini/antigravity-cli"; chmod 700 "$d"
timeout 10 security find-generic-password -s gemini -a antigravity -w 2>/dev/null | python3 -I -c '
import json, sys, os, base64
raw = sys.stdin.read().strip(); d = sys.argv[1]; fmt = sys.argv[2]
o = json.loads(base64.b64decode(raw.split(":", 1)[1]))
open(os.path.join(d, "token"), "w").write(o["token"]["access_token"])
o["token"].update(access_token="fd-placeholder", refresh_token="fd-placeholder", expiry="2099-01-01T00:00:00Z", expires_in=2147483647)
body = json.dumps(o)
if fmt == "keyring": body = "go-keyring-base64:" + base64.b64encode(body.encode()).decode()
p = os.path.join(d, "seed/.gemini/antigravity-cli/antigravity-oauth-token")
open(p, "w").write(body); os.chmod(p, 0o600)' "$d" "${SPIKE_TOKEN_FORMAT:-json}" || { echo "could not stage"; exit 1; }
chmod 600 "$d/token"

authmap=""; for h in $AUTH_HOSTS; do authmap="$authmap \"$h\" \"Bearer \$tok\";"; done
timeout 60 docker run -d --name fd-spike-proxy "${L[@]}" --read-only --tmpfs /tmp --tmpfs /run \
  --mount "type=bind,src=$d,dst=/run/fd-login" --mount "type=bind,src=$CA,dst=/run/fd-tls,readonly" \
  -e ONLY="${SPIKE_ONLY:-^/}" -e AUTHMAP="$authmap" \
  --entrypoint /bin/sh "$IMAGE" -c '
    tok=$(cat /run/fd-login/token); rm -f /run/fd-login/token
    ns=$(awk "\$1==\"nameserver\"{print \$2; exit}" /etc/resolv.conf)
    am=$(printf "%s" "$AUTHMAP" | sed "s|\$tok|$tok|g")
    cat > /tmp/nginx.conf <<CONF
worker_processes 1; pid /tmp/nginx.pid; error_log /dev/stderr error;
events {}
http {
  log_format paths "PATH \$host \$request_method \$uri \$status"; access_log /dev/stderr paths; client_body_temp_path /tmp/cb; proxy_temp_path /tmp/pt; fastcgi_temp_path /tmp/f;
  uwsgi_temp_path /tmp/u; scgi_temp_path /tmp/s; resolver $ns ipv6=off;
  map \$host \$fd_auth { default ""; $am }
  server {
    listen 443 ssl; http2 on; ssl_certificate /run/fd-tls/proxy.pem; ssl_certificate_key /run/fd-tls/proxy.key;
    location / { return 403; }
    location ~ "$ONLY" {
      proxy_pass https://\$host;
      proxy_ssl_server_name on; proxy_ssl_name \$host; proxy_ssl_verify on; proxy_ssl_verify_depth 4;
      proxy_ssl_trusted_certificate /etc/ssl/certs/ca-certificates.crt;
      proxy_http_version 1.1; proxy_set_header Host \$host;
      proxy_set_header Authorization \$fd_auth;
      proxy_buffering off; proxy_request_buffering off; proxy_read_timeout 3600s;
    }
  }
}
CONF
    unset tok am; exec /usr/sbin/nginx -c /tmp/nginx.conf -g "daemon off;"' >/dev/null || { echo "proxy did not start"; exit 1; }
aliases=(); for h in $HOSTS; do aliases+=(--alias "$h"); done
timeout 20 docker network connect "${aliases[@]}" "$NET" fd-spike-proxy || exit 1

s=$(date +%s)
out=$(timeout -k 10 ${SPIKE_TIMEOUT:-180} docker run --rm --name fd-spike-agent "${L[@]}" --network "$NET" --user 1000:1000 \
  --tmpfs /home/agent:uid=1000,gid=1000 --tmpfs /tmp \
  --mount "type=bind,src=$d/seed,dst=/run/fd-seed,readonly" --mount "type=bind,src=$CA/ca.pem,dst=/run/fd-tls/ca.pem,readonly" \
  -e HOME=/home/agent -e TMPDIR=/tmp -e SSL_CERT_FILE=/tmp/fd-ca-bundle.pem --entrypoint /bin/bash "$IMAGE" -c '
    cp -a /run/fd-seed/. /home/agent/ 2>/dev/null; cd /tmp
    cat /etc/ssl/certs/ca-certificates.crt /run/fd-tls/ca.pem > /tmp/fd-ca-bundle.pem
    curl -s -o /dev/null -m 8 -w "direct internet: %{http_code}\n" https://1.1.1.1/
    mkdir -p /tmp/w && cd /tmp/w
    /opt/fd/bin/agy -p "'"${SPIKE_PROMPT:-Reply with the single word ok}"'" --model '"$MODEL"' --output-format json
    echo "agy exit $?"
    echo "--- log"; rg -i "auth|token|error|fail|x509|certificate|https://" /home/agent/.gemini/antigravity-cli/cli.log | cut -c1-240 | tail -25' 2>&1)
echo "== agy: $(( $(date +%s) - s ))s"
printf '%s\n' "$out" | redact | tail -c ${SPIKE_TAIL:-5000}
echo; echo "  paths (host method path status):"
timeout 10 docker logs fd-spike-proxy 2>&1 | grep '^PATH ' \
  | sed -E 's/[0-9a-fA-F-]{32,}/<id>/g; s/[A-Za-z0-9_-]{24,}/<id>/g' | sort | uniq -c | sed 's/^/    /'
timeout 10 docker logs fd-spike-proxy 2>&1 | grep -v '^PATH ' | redact | tail -5
