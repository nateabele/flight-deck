# Planning agents in Linux containers: spike findings (2026-11-04)

Stream F of planning v2 wave 2. Probe script: `scripts/agent-container-spike.sh`. Image:
`Sources/IntakeKit/AgentContainer/Dockerfile`, tagged `flightdeck-agent:<first 16 hex of its sha256>`.

Host: macOS 26.5.1, OrbStack 2.2.5 (Docker 29.8.2, linux/arm64). **The Mac was under heavy load
during these runs** (load average 181–255 from other sessions), so every time below is inflated:
the brief's unloaded baseline for `docker run --rm --network none alpine true` is 0.47–0.55 s, and
the same command measured 1.52–2.69 s here.

## 1. Each CLI runs headless in linux/arm64

Installed as each vendor ships it for Linux, every download checked against a pinned sha256.

| Tool | `--version` inside the image |
|---|---|
| claude | 2.1.318 (Claude Code) |
| codex | codex-cli 0.166.0 (musl static) |
| grok | grok 1.0.30 (04b7ffed98c6) |
| opencode | 1.18.34 |
| agy | 1.5.0 |
| br | 0.6.0 |
| rg | ripgrep 15.2.0 |
| git | 2.47.3 (Debian trixie) |

Image size: 1975 MB.

## 3. Cost of one turn

| Step | Measured (loaded Mac) |
|---|---|
| `docker run --rm` of the image, no init (`/bin/true`) | 1.34–3.46 s (6 runs) |
| The same with AgentContainer's flags and firewall init | 1.54–2.01 s (6 runs) |
| alpine `true`, for comparison, same minute | 1.52–2.69 s |
| Start with this repo mounted read-only (3314 files) | 1.92 s |
| First `rg -c TODO .` over the repo, inside | 248 ms (second: 89 ms; on the Mac: 220 ms) |
| First `git log --oneline -200`, inside | 176 ms (second: 22 ms; on the Mac: 110 ms) |

The firewall init adds nothing measurable over the container start. A turn's own model latency
(seconds to minutes) dominates.

## 4. File access

A bind mount of the repo read-only and a draft folder read-write, both at their Mac paths:

| Probe | Result |
|---|---|
| reads a repo file | yes |
| writes in the repo | no (and nothing landed on the Mac) |
| writes the draft | yes (and the file landed on the Mac) |
| reads a sibling folder outside the repo | no |
| reads through a committed link out of the repo (`link-out`, `../../…/.ssh`) | no: the link resolves inside the container, where the target does not exist |
| sees the Mac home, `~/Library/Keychains`, other `/Users`, `/Volumes`, `/private/var/run` | no |
| mounts under `/Users`, `/private`, `/var/folders` | only the two granted |

## 5. The hole is closed

| Probe | Mac | Inside |
|---|---|---|
| processes visible | 1668 | 5 (docker-init, the init, the shell and its pipeline) |
| secret-named variables readable in `/proc/*/environ` (rereview-C N-3) | 953 across 1193 processes | 0 (`/proc/1/environ`: permission denied, it is root's) |
| `sysctl kern.procargs2` | readable | no such interface (Linux) |
| `SSH_AUTH_SOCK`, sockets under `/private` or `/var/run` | set | unset, 0 |
| identity | — | `agent` uid 1000, CapEff 0, CapBnd 0, NoNewPrivs 1 |
| agent can flush the firewall | — | no |

Network, with a TCP beacon on the Mac's loopback and another on all interfaces:

| Target | Without the firewall (control) | AgentContainer's run |
|---|---|---|
| `host.docker.internal` → Mac loopback | REACHED | refused |
| `host.orb.internal` → Mac loopback | REACHED | refused |
| `0.250.250.254` (OrbStack's host address) | REACHED | refused |
| the Mac's LAN address | REACHED | refused |
| the Mac's Tailscale address | REACHED | refused |
| `opencode serve` on the Mac (port 4096, rereview-C N-2) | REACHED | refused |
| `https://api.anthropic.com` | HTTP 404 | HTTP 404 |
| `https://chatgpt.com` | HTTP 403 | HTTP 403 |
| `https://1.1.1.1` by address | HTTP 301 | HTTP 301 |
| DNS | resolves | resolves (the runtime's resolver only, port 53) |
| IPv6 | off | off |

So OrbStack's host access reaches every Mac loopback service by default, and the firewall in
`fd-agent-init` is what closes it. Without it a container is no better than stream C's sandbox
on N-2.

## 2. Logins (pending)

Measured in the next commit.
