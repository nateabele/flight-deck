# The image every headless planning agent runs in, and its login proxy (planning v2 wave 2,
# stream F).
#
# Flight Deck builds it on first use and tags it `flightdeck-agent:<sha256 of this file>`
# (`AgentContainer.imageTag`), so any edit here is a new tag and a rebuild. Every input is pinned:
# the base by digest, the Debian packages by a fixed snapshot.debian.org timestamp, and each CLI by
# version and checksum (the vendors' own published checksums where they publish one). It builds
# the same on any later day. Never a floating tag.
FROM debian:trixie-slim@sha256:f6b08b09a05725f9431502d3b5714f5c4576e82c1a84fa1debe0c24a7e0c3ec4

# Review F-4: Debian packages from snapshot.debian.org at one fixed timestamp, so a security
# update that leaves the live mirror can never make this file unbuildable. Plain http: apt checks
# every index against Debian's signing keys, already in the base image. Slow (measured: about
# 5 minutes for the index, once) and rate-limited (measured: "503 TooManyRequests" on a clean
# build), hence the long timeouts and the retries; packages already fetched stay in apt's cache.
RUN rm -f /etc/apt/sources.list.d/debian.sources \
 && printf '%s\n' \
      'deb [check-valid-until=no] http://snapshot.debian.org/archive/debian/20261101T000000Z trixie main' \
      'deb [check-valid-until=no] http://snapshot.debian.org/archive/debian-security/20261101T000000Z trixie-security main' \
      > /etc/apt/sources.list \
 && for try in 1 2 3 4 5 6; do \
      apt-get -o Acquire::Retries=5 -o Acquire::http::Timeout=120 update \
      && apt-get -o Acquire::Retries=5 -o Acquire::http::Timeout=120 install -y --no-install-recommends \
           ca-certificates curl git iptables nginx openssl \
      && break; \
      [ "$try" = 6 ] && exit 1; sleep $((try * 30)); \
    done \
 && rm -rf /var/lib/apt/lists/*

# name, url, sha256: each CLI as its vendor ships it for linux/arm64.
#   claude    2.1.318  downloads.claude.ai (sha256 from the release's manifest.json)
#   codex     0.166.0  github.com/openai/codex release (musl static)
#   grok      1.0.30   x.ai/cli
#   opencode  1.18.34  github.com/anomalyco/opencode release
#   agy       1.5.0    Antigravity's release manifest (vendor publishes sha512; sha256 here)
#   br        0.6.0    github.com/Dicklesworthstone/beads_rust (vendor .sha256)
#   rg        15.2.0   github.com/BurntSushi/ripgrep
# The five CLIs are execute-only (0711, root's): Linux marks a process started from a file it
# cannot read as non-dumpable, so the agent's own shell, the same uid, cannot open the CLI's
# /proc/<pid>/environ, fd/ or mem (measured: root-owned 0400). No login is in there to find
# (the proxy holds it), but the CLI's memory is still the CLI's.
RUN set -eu; mkdir -p /opt/fd/bin /tmp/fd; cd /tmp/fd; \
    fetch() { curl -fsSL --retry 3 -o "$1" "$2"; echo "$3  $1" | sha256sum -c -; }; \
    fetch claude https://downloads.claude.ai/claude-code-releases/2.1.318/linux-arm64/claude \
      53a0d7e219d7b0804ecba5dbc002745e89f786cc946d2de85a6470d5b2d1fb06; \
    install -m 0711 claude /opt/fd/bin/claude; \
    fetch codex.tgz https://github.com/openai/codex/releases/download/rust-v0.166.0/codex-aarch64-unknown-linux-musl.tar.gz \
      94eb707605ec2646b2e05b7edf7c4e7b3ccf02b16237c34ae9beb8cfb7f810a9; \
    tar xzf codex.tgz; install -m 0711 codex-aarch64-unknown-linux-musl /opt/fd/bin/codex; \
    fetch grok https://x.ai/cli/grok-1.0.30-linux-aarch64 \
      aad8c3c8a8b294c21377df60d368507f4bcd3530c6c30af10ee02a54cec188cc; \
    install -m 0711 grok /opt/fd/bin/grok; \
    fetch opencode.tgz https://github.com/anomalyco/opencode/releases/download/v1.18.34/opencode-linux-arm64.tar.gz \
      bbdb3f00c2c51e42e315525233151309724226a8776da8e9145e3b0fa3d5310f; \
    tar xzf opencode.tgz; install -m 0711 opencode /opt/fd/bin/opencode; \
    fetch agy.tgz https://storage.googleapis.com/antigravity-public/antigravity-cli/1.5.0-5269980577660928/linux-arm/cli_linux_arm64.tar.gz \
      87e73a5ab4ecb3a9668660d259dafd13f5443149da0113664d59129a21a62ba4; \
    tar xzf agy.tgz; install -m 0711 antigravity /opt/fd/bin/agy; \
    fetch br.tgz https://github.com/Dicklesworthstone/beads_rust/releases/download/v0.6.0/br-0.6.0-linux_arm64.tar.gz \
      dd865e02f05a5efa84aca25e70c4f054b358cb71e42580af97cf41fda52b46f5; \
    tar xzf br.tgz; install -m 0755 br /opt/fd/bin/br; \
    fetch rg.tgz https://github.com/BurntSushi/ripgrep/releases/download/15.2.0/ripgrep-15.2.0-aarch64-unknown-linux-gnu.tar.gz \
      a740b91c82eaf9914cfedd353572f2791cbe0162c84101ee0951058f4dcbc90d; \
    tar xzf rg.tgz; install -m 0755 ripgrep-15.2.0-aarch64-unknown-linux-gnu/rg /opt/fd/bin/rg; \
    cd /; rm -rf /tmp/fd

# codex's helpers, beside it where it looks for them: its shell tool runs through the code-mode
# host (measured: without it, "the command runner failed to start"). Digests are GitHub's own.
RUN set -eu; cd /tmp; \
    for helper in code-mode-host:ac98d1f878e353a16cba711fd47bfef2f6c814109bdd819ee2b6b6d6a19701e7 \
                  exec-server:eeaa137b0e438843ef22a1406236ee6cb6e315ec7871b848db428de50a7ac2e5; do \
      name=codex-${helper%%:*}; \
      curl -fsSL --retry 3 -o "$name.tgz" "https://github.com/openai/codex/releases/download/rust-v0.166.0/$name-aarch64-unknown-linux-musl.tar.gz"; \
      echo "${helper#*:}  $name.tgz" | sha256sum -c -; \
      tar xzf "$name.tgz"; install -m 0711 "$name-aarch64-unknown-linux-musl" "/opt/fd/bin/$name"; rm -f "$name"*; \
    done

# The agent's account, and the proxy's: no password, no sudo, no capabilities once the init
# scripts hand over.
RUN useradd --uid 1000 --create-home --home-dir /home/agent --shell /bin/bash agent \
 && useradd --uid 1001 --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin fd-proxy

# Shared by both init scripts: a watchdog that kills every process in the container once the
# runner's heartbeat stops (review F-5, re-review F-5). Flight Deck rewrites
# /run/fd-heartbeat/beat (read-only here) with a new counter every 5 s; when the counter has not
# changed for 45 s, the Flight Deck that started this turn is gone. The loop forks nothing: `read`
# from the file, `printf '%(%s)T'` for the time, `read -t` on a FIFO to wait and `kill` are bash
# builtins, so an agent that uses up the container's pids cannot stop it (measured: the old
# loop's `date`/`stat` forks failed, and it exited). It fails closed: any step that fails kills
# the container. It needs CAP_KILL, which the init holds and the agent and proxy never get.
COPY --chmod=0755 <<'WATCH' /opt/fd/bin/fd-watchdog
#!/bin/bash
beat=/run/fd-heartbeat/beat
stop() { echo "fd-watchdog: $1; stopping" >&2; kill -KILL -1; exit 0; }
tick=/run/fd-watchdog-tick
mkfifo -m 0600 "$tick" || stop "no timer"
exec 3<>"$tick" || stop "no timer"
read -r last < "$beat" || stop "no heartbeat"
printf -v since '%(%s)T' -1 || stop "no clock"
while :; do
  read -r -t 5 -u 3 _
  [ $? -gt 128 ] || stop "the timer failed"
  read -r now_beat < "$beat" || stop "the heartbeat is unreadable"
  printf -v now '%(%s)T' -1 || stop "no clock"
  if [[ "$now_beat" != "$last" ]]; then last=$now_beat; since=$now
  elif (( now - since > 45 )); then stop "Flight Deck's heartbeat stopped $(( now - since ))s ago"
  fi
done
WATCH

# The agent container's init. Runs as root with NET_ADMIN, SETUID, SETGID, SETPCAP and KILL.
#   - Network: the container is on an internal-only Docker network whose one other member is the
#     turn's proxy (`fd-proxy`). The firewall allows loopback (Docker's DNS) and the proxy, and
#     drops everything else, IPv6 included. The agent has no route to the internet or the Mac.
#   - Home: a fresh tmpfs every turn (review F-2), seeded from /run/fd-seed (the CLI's
#     placeholder login and the session files `--resume` needs, staged by Flight Deck). After the
#     CLI exits, every agent process is killed and the session folders named in FD_SESSION_PATHS
#     are copied to /run/fd-out for Flight Deck to import, file by file. Nothing else survives.
#   - TLS: /run/fd-tls/ca.pem is the proxy's per-turn CA; it is added to a bundle in /tmp that
#     SSL_CERT_FILE names, for CLIs that only talk HTTPS to the proxy (codex).
# Any step that fails stops the run before the agent starts.
COPY --chmod=0755 <<'INIT' /opt/fd/bin/fd-agent-init
#!/bin/bash
set -euo pipefail
fail() { echo "fd-agent-init: $*" >&2; exit 125; }
ipt=/usr/sbin/iptables
$ipt -A OUTPUT -o lo -j ACCEPT || fail "could not allow loopback"
# FD_NO_PROXY: a command that is no agent CLI (a test's stand-in) gets no network at all.
if [ -z "${FD_NO_PROXY:-}" ]; then
  proxy=$(getent ahostsv4 fd-proxy | awk '{ print $1; exit }')
  [ -n "$proxy" ] || fail "the turn's proxy is not on this network"
  # 443: a CLI that reaches its hosts by name (agy, `byname`), which the proxy serves as 8443.
  $ipt -A OUTPUT -d "$proxy" -p tcp -m multiport --dports 443,8080,8443 -j ACCEPT || fail "could not allow the proxy"
fi
$ipt -P OUTPUT DROP || fail "could not close the network"
if /usr/sbin/ip6tables -L >/dev/null 2>&1; then /usr/sbin/ip6tables -A OUTPUT -o lo -j ACCEPT && /usr/sbin/ip6tables -P OUTPUT DROP || fail "could not drop IPv6"; fi
/opt/fd/bin/fd-watchdog &
as_agent() { setpriv --reuid=agent --regid=agent --init-groups --inh-caps=-all --bounding-set=-all --no-new-privs -- "$@"; }
[ -f /run/fd-tls/ca.pem ] && cat /etc/ssl/certs/ca-certificates.crt /run/fd-tls/ca.pem > /tmp/fd-ca-bundle.pem && chmod 0644 /tmp/fd-ca-bundle.pem
[ -d /run/fd-seed ] && { as_agent cp -R --no-dereference --no-preserve=ownership /run/fd-seed/. /home/agent/ || fail "could not seed the home"; }
as_agent "$@" &
child=$!
trap 'kill -TERM "$child" 2>/dev/null' TERM INT HUP
set +e
wait "$child"; rc=$?
while kill -0 "$child" 2>/dev/null; do wait "$child"; rc=$?; done
set -e
# The CLI is done: stop whatever it left running, then hand its sessions out.
kill -KILL -1 2>/dev/null || true
# As the agent: the home is the agent's (0700), and root here has no DAC override.
if [ -d /run/fd-out ] && [ -n "${FD_SESSION_PATHS:-}" ]; then
  as_agent /usr/bin/bash -c '
    IFS=: read -ra roots <<< "$FD_SESSION_PATHS"
    for root in "${roots[@]}"; do
      [[ "$root" != *..* && -e "$HOME/$root" && ! -L "$HOME/$root" ]] || continue
      mkdir -p "/run/fd-out/$(dirname "$root")" && cp -R --no-dereference "$HOME/$root" "/run/fd-out/$(dirname "$root")/" || true
    done' || true
fi
exit "$rc"
INIT

# The proxy container's init (review F-1): the agent's login lives here and nowhere else. Runs as
# root with the same capabilities and CHOWN, closes the network to the Mac and the LAN (outbound to private
# ranges dropped, replies to the agent allowed), makes a per-turn CA and a certificate for
# `fd-proxy` (the CA's certificate goes to /run/fd-tls for the agent; both keys stay in this
# container's memory), writes nginx's configuration from /run/fd-login (the token is then removed
# from that folder, so from the Mac), and runs nginx as `fd-proxy`. nginx passes each listener to
# one fixed upstream host and sets the auth header; it logs no request, header or body.
COPY --chmod=0755 <<'PROXY' /opt/fd/bin/fd-proxy-init
#!/bin/bash
set -euo pipefail
fail() { echo "fd-proxy-init: $*" >&2; exit 125; }
ipt=/usr/sbin/iptables
$ipt -A OUTPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT || fail "could not allow replies"
$ipt -A OUTPUT -o lo -j ACCEPT || fail "could not allow loopback"
resolvers=$(awk '$1 == "nameserver" && $2 !~ /:/ { print $2 }' /etc/resolv.conf)
for ns in $resolvers; do
  $ipt -A OUTPUT -d "$ns" -p udp --dport 53 -j ACCEPT && $ipt -A OUTPUT -d "$ns" -p tcp --dport 53 -j ACCEPT || fail "could not allow DNS"
done
for net in 0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16 172.16.0.0/12 192.0.0.0/24 \
           192.168.0.0/16 198.18.0.0/15 224.0.0.0/4 240.0.0.0/4; do
  $ipt -A OUTPUT -d "$net" -j DROP || fail "could not drop $net"
done
# Re-review NEW-1: only the turn's agent, on its internal network, may connect.
# The network's gateway is in that subnet too, and the runtime routes other containers' traffic
# through it (measured: a container on the default bridge reached the proxy's internal address
# from the gateway's), so the gateway is dropped first.
[[ "${FD_AGENT_SUBNET:-}" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}/[0-9]{1,2}$ ]] || fail "no agent subnet"
[[ "${FD_AGENT_GATEWAY:-}" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || fail "no agent gateway"
$ipt -A INPUT -i lo -j ACCEPT && $ipt -A INPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT \
  && $ipt -A INPUT -s "$FD_AGENT_GATEWAY" -j DROP \
  && $ipt -A INPUT -s "$FD_AGENT_SUBNET" -p tcp -m multiport --dports 8080,8443 -j ACCEPT \
  && $ipt -P INPUT DROP || fail "could not close the proxy to everyone but its agent"
if /usr/sbin/ip6tables -L >/dev/null 2>&1; then
  /usr/sbin/ip6tables -A OUTPUT -o lo -j ACCEPT && /usr/sbin/ip6tables -P OUTPUT DROP \
    && /usr/sbin/ip6tables -A INPUT -i lo -j ACCEPT && /usr/sbin/ip6tables -P INPUT DROP || fail "could not drop IPv6"
fi
/opt/fd/bin/fd-watchdog &
umask 077
mkdir -p /run/fd-proxy
cd /run/fd-proxy
# /run/fd-login/upstream: a first line `<host> <auth>`, auth `bearer` (the token file's value as
# a bearer) or `none`, then `allow <regex>` lines (re-review NEW-2): the paths this CLI's turns
# use. Every other path gets a 403 here, never reaches the host, and is logged by method and path
# alone. A `host <name>` line starts another host the same login goes to, with its own `allow`
# lines (agy's account check). `byname`: the CLI has no base-URL setting and reaches its hosts by
# their own names (agy), so the certificate names them and 443 is served as 8443 is. The agent
# reaches these hosts and no other.
[ -f /run/fd-login/upstream ] || fail "no upstream"
token=""
[ -f /run/fd-login/token ] && token=$(cat /run/fd-login/token)
rm -f /run/fd-login/token
[[ "$token" =~ ^[A-Za-z0-9._~+/=-]*$ ]] || fail "the login has characters a header cannot carry"
ns=$(echo $resolvers | awk '{ print $1 }')
{ read -r host auth; mapfile -t lines; } < /run/fd-login/upstream
[[ "$host" =~ ^[a-z0-9.-]+$ ]] || fail "bad upstream"
case "$auth" in bearer) [ -n "$token" ] || fail "no token" ;; none) ;; *) fail "bad auth" ;; esac
hosts=("$host"); rules=(""); byname=0
for line in "${lines[@]}"; do
  case "$line" in
    "host "*) h=${line#host }; [[ "$h" =~ ^[a-z0-9.-]+$ ]] || fail "bad upstream"; hosts+=("$h"); rules+=("") ;;
    byname) byname=1 ;;
    "allow "*) rules[$(( ${#hosts[@]} - 1 ))]+="$line"$'\n' ;;
    *) fail "bad upstream line" ;;
  esac
done
for r in "${rules[@]}"; do [ -n "$r" ] || fail "no allowed paths"; done
san="DNS:fd-proxy"; addrs=()
if [ "$byname" = 1 ]; then
  # The proxy is about to answer to these names on the agent's network, where the runtime's DNS
  # would then give its own address for them: each is resolved now, before Flight Deck joins it to
  # that network (it waits for the CA below), and that address is the one it passes to.
  for h in "${hosts[@]}"; do
    san="$san,DNS:$h"
    a=$(getent ahostsv4 "$h" | awk '{ print $1; exit }')
    [[ "$a" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || fail "could not resolve $h"
    addrs+=("$a")
  done
  $ipt -t nat -A PREROUTING -p tcp --dport 443 -j REDIRECT --to-ports 8443 || fail "could not serve 443"
fi
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=Flight Deck agent proxy" -keyout ca.key -out ca.pem \
  -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign >/dev/null 2>&1 || fail "no CA"
openssl req -newkey rsa:2048 -nodes -subj "/CN=fd-proxy" -keyout tls.key -out tls.csr >/dev/null 2>&1 || fail "no key"
printf 'subjectAltName=%s\nbasicConstraints=CA:FALSE\nextendedKeyUsage=serverAuth\n' "$san" > tls.ext
openssl x509 -req -in tls.csr -CA ca.pem -CAkey ca.key -CAcreateserial -days 2 -extfile tls.ext -out tls.pem >/dev/null 2>&1 || fail "no certificate"
rm -f ca.key tls.csr tls.ext ca.srl
# One server per host, the first the default (`fd-proxy`, and any name nothing else claims).
server() {
  local h=$1 first=$2 up=${4:-$1} rule
  echo "  server {"
  if [ "$first" = 1 ]; then
    echo "    listen 8080 default_server; listen 8443 ssl default_server;"
  else
    echo "    listen 8080; listen 8443 ssl; server_name $h;"
  fi
  echo "    ssl_certificate /run/fd-proxy/tls.pem; ssl_certificate_key /run/fd-proxy/tls.key;"
  while IFS= read -r rule; do
    [ -n "$rule" ] || continue
    # `allow ANY <regex>`, or `allow GET <regex>`: GET alone and no query string (F-R18).
    [[ "$rule" =~ ^allow\ (ANY|GET)\ (\^/[][A-Za-z0-9/._:()|*+?-]*\$)$ ]] || fail "bad allowed path"
    echo "    location ~ \"${BASH_REMATCH[2]}\" {"
    if [ "${BASH_REMATCH[1]}" = GET ]; then
      echo "      set \$fd_refuse 0; access_log /run/fd-proxy/refused fd_refused if=\$fd_refuse;"
      echo "      if (\$request_method != GET) { set \$fd_refuse 1; return 403 \"fd-proxy: path not allowed\\n\"; }"
      echo "      if (\$args != \"\") { set \$fd_refuse 1; return 403 \"fd-proxy: path not allowed\\n\"; }"
    fi
    # Re-review 2, H-1: send the path that was checked. With a variable and no URI, nginx would
    # pass the agent's raw request line (`/x/../v1/messages`, `//v1/messages`), which only
    # normalised to the allowed `$uri`; `$uri` is that allowed path itself.
    echo "      set \$fd_up $up; proxy_pass https://\$fd_up\$uri\$is_args\$args;"
    echo "      proxy_ssl_server_name on; proxy_ssl_name $h; proxy_ssl_verify on; proxy_ssl_verify_depth 4;"
    echo "      proxy_ssl_trusted_certificate /etc/ssl/certs/ca-certificates.crt;"
    echo "      proxy_http_version 1.1; proxy_set_header Host $h;"
    echo "      proxy_set_header Upgrade \$http_upgrade; proxy_set_header Connection \$fd_connection;"
    if [ "$auth" = bearer ]; then
      echo "      proxy_set_header Authorization \$fd_auth;"
    else
      echo "      proxy_set_header Authorization \"\";"
    fi
    echo "      proxy_buffering off; proxy_request_buffering off; proxy_read_timeout 3600s; proxy_send_timeout 3600s;"
    echo "    }"
  done <<< "$3"
  echo '    location / { access_log /run/fd-proxy/refused fd_refused; default_type text/plain; return 403 "fd-proxy: path not allowed\n"; }'
  echo "  }"
}
{
  echo 'worker_processes 1; pid /tmp/nginx.pid; error_log stderr crit;'
  echo 'events {}'
  echo 'http {'
  echo '  access_log off; server_tokens off; client_max_body_size 64m;'
  echo '  log_format fd_refused "fd-proxy refused $request_method $host$uri";'
  echo '  client_body_temp_path /tmp/cb; proxy_temp_path /tmp/pt; fastcgi_temp_path /tmp/f; uwsgi_temp_path /tmp/u; scgi_temp_path /tmp/s;'
  echo "  resolver $ns ipv6=off valid=60s;"
  echo '  map $http_upgrade $fd_connection { default upgrade; "" close; }'
  [ "$auth" = bearer ] && echo '  include /run/fd-auth/auth.conf;'
  for i in "${!hosts[@]}"; do server "${hosts[$i]}" $(( i == 0 )) "${rules[$i]}" "${addrs[$i]:-}"; done
  echo '}'
} > nginx.conf
# The bearer lives in its own file, which a newer login replaces while the turn runs (an agy
# token lasts an hour, a turn up to three): Flight Deck writes `token` into /run/fd-login again,
# root here checks it, rewrites auth.conf and has nginx reload. Requests already on their way
# finish on the old token; every new one carries the new. The folder is root's, so the root
# process (no DAC_OVERRIDE) can replace the file that nginx, as fd-proxy, reads.
mkdir -m 0711 /run/fd-auth || fail "no auth folder"
auth_conf() {
  local tmp=/run/fd-auth/.auth.conf
  rm -f "$tmp"
  printf 'map $host $fd_auth { default "Bearer %s"; }\n' "$1" > "$tmp" && chown fd-proxy:fd-proxy "$tmp" \
    && mv -f "$tmp" /run/fd-auth/auth.conf
}
if [ "$auth" = bearer ]; then auth_conf "$token" || fail "could not write the login for nginx"; fi
unset token
rm -f /run/fd-login/upstream
install -m 0644 ca.pem /run/fd-tls/ca.pem || fail "could not publish the CA"
# nginx, as fd-proxy, cannot open the container's stderr: its refusals go through a FIFO that root
# copies there, for Flight Deck to read at teardown.
mkfifo -m 0600 /run/fd-proxy/refused || fail "no refusal log"
exec 4<>/run/fd-proxy/refused || fail "no refusal log"
cat <&4 >&2 &
exec 4<&-
chown fd-proxy:fd-proxy /run/fd-proxy/nginx.conf /run/fd-proxy/tls.pem /run/fd-proxy/tls.key /run/fd-proxy/refused /run/fd-proxy || fail "could not hand the configuration to nginx"
setpriv --reuid=fd-proxy --regid=fd-proxy --init-groups --inh-caps=-all --bounding-set=-all --no-new-privs -- \
  /usr/sbin/nginx -e stderr -c /run/fd-proxy/nginx.conf -g 'daemon off;' &
nginx=$!
trap 'kill -TERM "$nginx" 2>/dev/null' TERM INT
if [ "$auth" = bearer ]; then
  (
    while kill -0 "$nginx" 2>/dev/null; do
      if [ -f /run/fd-login/token ]; then
        # Never fatal: under `set -e` a failed read would end every renewal after it.
        next=$(cat /run/fd-login/token 2>/dev/null || true)
        rm -f /run/fd-login/token
        if [[ -n "$next" && "$next" =~ ^[A-Za-z0-9._~+/=-]*$ ]] && auth_conf "$next"; then
          kill -HUP "$nginx" && echo "fd-proxy: login renewed" >&2
        else
          echo "fd-proxy: a renewed login was refused" >&2
        fi
        unset next
      fi
      sleep 1
    done
  ) &
fi
wait "$nginx"
PROXY

ENV PATH=/opt/fd/bin:/usr/local/bin:/usr/bin:/bin HOME=/home/agent
ENTRYPOINT ["/opt/fd/bin/fd-agent-init"]
