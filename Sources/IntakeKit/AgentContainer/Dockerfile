# The image every headless planning agent runs in (planning v2 wave 2, stream F).
#
# Flight Deck builds it on first use and tags it `flightdeck-agent:<sha256 of this file>`
# (`AgentContainerImage.tag`), so any edit here is a new tag and a rebuild. Every input is
# pinned: the base by digest, the Debian packages it adds by exact version, and each CLI by
# version and checksum (the vendors' own published checksums where they publish one). Never a
# floating tag. To move a version: change it here, with its checksum, and the tag follows.
FROM debian:trixie-slim@sha256:f6b08b09a05725f9431502d3b5714f5c4576e82c1a84fa1debe0c24a7e0c3ec4

# Exact versions from Debian's own mirror. Not snapshot.debian.org: measured 2026-11-04, it
# retried every package for ~15 s and the build was killed at 260 s. When Debian supersedes a
# pin (a security update), this step fails with apt's "version not found", Flight Deck runs its
# agents in the sandbox with that reason logged, and the pin is moved here.
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates=20250419+deb13u1 curl=8.14.1-2+deb13u7 \
      git=1:2.47.3-0+deb13u1 iptables=1.8.11-2 \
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
# /proc/<pid>/environ, fd/ or mem, where its login lives once read (measured: root-owned 0400).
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

# The agent's account: no password, no sudo, no capabilities once `fd-agent-init` hands over.
RUN useradd --uid 1000 --create-home --home-dir /home/agent --shell /bin/bash agent

# Runs as root with NET_ADMIN, only long enough to close the network to the host, then becomes
# `agent` with every capability gone (bounding set included) and no way to gain one back.
#   - The host is unreachable: every private, link-local, carrier-NAT (Tailscale) and
#     "this network" range is dropped, which covers OrbStack's host address (0.250.250.254),
#     `host.docker.internal`, the Mac's LAN address and every other machine on the LAN. The
#     names the runtime gives the host are resolved here and dropped by address as well.
#   - DNS reaches only the resolver in /etc/resolv.conf, on port 53 alone.
#   - IPv6 is off (`--sysctl net.ipv6.conf.all.disable_ipv6=1`), and dropped here too.
#   - The internet stays open: agents must reach their APIs.
# Any rule that fails stops the run before the agent starts: it never runs unconfined.
COPY --chmod=0755 <<'INIT' /opt/fd/bin/fd-agent-init
#!/bin/bash
set -euo pipefail
fail() { echo "fd-agent-init: $*" >&2; exit 125; }
for ns in $(awk '$1 == "nameserver" { print $2 }' /etc/resolv.conf); do
  case "$ns" in *:*) continue ;; esac
  /usr/sbin/iptables -A OUTPUT -d "$ns" -p udp --dport 53 -j ACCEPT || fail "could not allow DNS"
  /usr/sbin/iptables -A OUTPUT -d "$ns" -p tcp --dport 53 -j ACCEPT || fail "could not allow DNS"
done
/usr/sbin/iptables -A OUTPUT -o lo -j ACCEPT || fail "could not allow loopback"
for name in host.docker.internal host.orb.internal gateway.docker.internal docker.for.mac.localhost; do
  for addr in $(getent ahostsv4 "$name" 2>/dev/null | awk '{ print $1 }' | sort -u); do
    /usr/sbin/iptables -A OUTPUT -d "$addr" -j DROP || fail "could not drop $name"
  done
done
for net in 0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16 172.16.0.0/12 192.0.0.0/24 \
           192.168.0.0/16 198.18.0.0/15 224.0.0.0/4 240.0.0.0/4; do
  /usr/sbin/iptables -A OUTPUT -d "$net" -j DROP || fail "could not drop $net"
done
gateway=$(awk '$2 == "00000000" { printf "%d.%d.%d.%d\n", "0x" substr($3,7,2), "0x" substr($3,5,2), "0x" substr($3,3,2), "0x" substr($3,1,2) }' /proc/net/route | head -1)
[ -n "$gateway" ] && { /usr/sbin/iptables -A OUTPUT -d "$gateway" -j DROP || fail "could not drop the gateway"; }
if [ -x /usr/sbin/ip6tables ] && /usr/sbin/ip6tables -L >/dev/null 2>&1; then
  /usr/sbin/ip6tables -A OUTPUT -o lo -j ACCEPT && /usr/sbin/ip6tables -A OUTPUT -j DROP || fail "could not drop IPv6"
fi
# The turn's login (`AgentLogin`): Flight Deck mounts a folder at /run/fd-login holding the
# files and a `manifest` of `<name> TAB <path in the agent's home>`. Each file moves to /run/fd-live
# (root's, in memory, and off the Mac at once) and its path in the home becomes a link to it. The
# CLI reads it there for the whole turn (measured: claude, codex and grok each read it many times).
# No tool the CLI starts can: `FD_LANDLOCK` makes every shell, `rg` and `git` (`fd-landlock`)
# start under a Landlock ruleset that grants all of / but /run/fd-live, inherited by everything
# they run.
as_agent() { setpriv --reuid=agent --regid=agent --init-groups -- "$@"; }
if [ -f /run/fd-login/manifest ]; then
  mkdir -m 0755 /run/fd-live
  while IFS=$'\t' read -r name target; do
    [[ "$name" =~ ^[A-Za-z0-9._-]+$ && "$target" == /home/agent/* && "$target" != *..* ]] || fail "bad login entry"
    install -m 0444 "/run/fd-login/$name" "/run/fd-live/$name" || fail "could not hand over the login"
    rm -f "/run/fd-login/$name"
    as_agent mkdir -p "$(dirname "$target")" && as_agent ln -sfn "/run/fd-live/$name" "$target" || fail "could not place the login"
  done < /run/fd-login/manifest
  rm -f /run/fd-login/manifest
fi
export FD_LANDLOCK=1
exec setpriv --reuid=agent --regid=agent --init-groups --inh-caps=-all --bounding-set=-all --no-new-privs -- "$@"
INIT

# The tools a CLI starts by path, each behind `fd-landlock` (the real binary under
# /usr/libexec/fd): bash and dash (every shell tool, `sh` included), rg (claude's and the
# agents' search) and git. A process already under the ruleset (`FD_LANDLOCKED`) adds no layer.
COPY --chmod=0755 <<'WRAP' /usr/libexec/fd/fd-landlock
#!/usr/libexec/fd/bash
real=$1; shift
if [ -n "${FD_LANDLOCK:-}" ] && [ -z "${FD_LANDLOCKED:-}" ]; then
  all=execute,write-file,read-file,read-dir,remove-dir,remove-file,make-char,make-dir,make-reg,make-sock,make-fifo,make-block,make-sym,refer,truncate
  # Every folder may be listed (names only); /run/fd-live's files may not be read.
  rules=(--landlock-rule "path-beneath:read-dir:/")
  for d in /* /run/*; do
    case "$d" in /run|/run/fd-live) continue ;; esac
    [ -d "$d" ] && rules+=(--landlock-rule "path-beneath:$all:$d")
  done
  export FD_LANDLOCKED=1
  exec /usr/bin/setpriv --landlock-access fs "${rules[@]}" -- "$real" "$@"
fi
exec "$real" "$@"
WRAP
RUN set -eu; for tool in /usr/bin/bash /usr/bin/dash /opt/fd/bin/rg /usr/bin/git; do \
      name=$(basename "$tool"); mv "$tool" "/usr/libexec/fd/$name"; \
      printf '#!/usr/libexec/fd/bash\nexec /usr/libexec/fd/fd-landlock /usr/libexec/fd/%s "$@"\n' "$name" > "$tool"; \
      chmod 0755 "$tool"; \
    done; \
    bash -c 'echo wrapped' && sh -c 'echo wrapped' && git --version && /opt/fd/bin/rg --version >/dev/null

ENV PATH=/opt/fd/bin:/usr/local/bin:/usr/bin:/bin HOME=/home/agent
ENTRYPOINT ["/opt/fd/bin/fd-agent-init"]
