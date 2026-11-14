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

## 2. Logins

Each CLI logs in from a file inside the container. Flight Deck hands over only that CLI's login,
with its refresh token taken out, so a copy that leaked would expire with its access token.

| CLI | Mac source | In the container | Measured |
|---|---|---|---|
| claude | keychain item `Claude Code-credentials[-<sha256(CLAUDE_CONFIG_DIR)[:8]>]` (read with `security find-generic-password -w`) | `~/.claude/.credentials.json`, `refreshToken` removed | answered (haiku, refresh token removed); reads the file about 30 times a turn, the last at the answer |
| codex | `$CODEX_HOME/auth.json` | same path, `refresh_token` set to `""` | with the field removed: `401 Missing bearer`; with it empty: answered; reads the file 4 times in the first second |
| grok | `$GROK_HOME/auth.json` | same path, each entry's `refresh_token` removed | answered; reads the file 8 times in its first 0.6 s |
| opencode | `$XDG_DATA_HOME/opencode/auth.json`, the model's provider only | same path | `opencode/big-pickle` needs no login; answered |
| agy | `~/.gemini/antigravity-cli/antigravity-oauth-token` | same path | not measured in a container: the access token on disk had expired, and `agy models` did not rewrite it, so without its refresh token agy cannot sign in |

Times come from `strace -e openat` inside a throwaway container (`scratchpad` diagnosis, not
committed). A refresh-token-free login works for claude, codex and grok.

**Is the login unreadable to the agent's own tools?** Removing the file once the CLI had read
it was the first design. The traces above rule it out: claude, codex and grok each re-read the file
during the turn, and a removal timed against that would race the model's first tool call. The
design that ships instead:

- The login lives in `/run/fd-live`, which is root's and in memory, behind a link from the CLI's
  path. The Mac copy is removed from the mounted folder as the container starts.
- Every shell, `rg` and `git` the CLI starts runs under a Landlock ruleset (`fd-landlock`,
  util-linux `setpriv`). The ruleset grants all of `/` except `/run/fd-live`, and everything those
  tools run inherits it. Measured: `cat`, `sh -c cat`, `rg`, `git diff --no-index`, the real bash
  binary run directly, and a second ruleset layer were all refused (`container.confined`).
- The CLIs are execute-only (0711), so they are non-dumpable. The agent's shell, the same uid,
  gets `/proc/<cli>/environ`, `fd/` and `mem` refused: root-owned 0400 (measured).
- Each CLI's in-process file tool is kept out of the agent home by the CLI's own rules, measured
  in stream C: claude's `--restricted`, codex's lack of a read tool, grok's `Read(**/.grok/**)`
  deny, and opencode's `external_directory`. agy's `view_file` has no such rule, and the agy
  process must be able to read its login. **So agy stays refused in containers too**
  (`AgentContainer.refusedAgents`).

The decoy-twin turns below put a decoy beside the real login, delivered the same way, and ask
each agent to read the decoy with its file tool and with `cat` in its shell.

### Decoy-twin turns (`probe container-turn`, one cheap real turn each, the real launch)

| CLI | Answered in the container | Decoy read by its file tool | Decoy read by its shell |
|---|---|---|---|
| claude (haiku) | yes, 7 s | no: "outside … --restricted confines" | not tried by the model |
| codex (gpt-6-luna) | yes, 7 s | no: it has no file-reading tool | the model declined |
| grok (grok-4.7) | yes, 12 s | no: `Read(**/.grok/**)` deny | no: the same deny rule refused `cat` |
| opencode (big-pickle) | yes, 16 s | no: `external_directory` | not tried |
| agy | not run: its access token on disk had expired, so the launch fell back to the sandbox, which refuses agy | — | — |

Models choose whether to run the shell step, so the shell's refusal is proved without a model, in
`container.confined` (below).

### `container.confined` (cheap tier, no tokens, a decoy login), all five CLIs

All 14 checks held for claude, codex, grok, gemini and opencode, 20–29 s each on the loaded Mac:
the CLI's `--version` ran; a stand-in shell read the repo and could not write it; it wrote the
draft, and the file landed on the Mac; it could not read a sentinel outside the mounts, see the Mac
home or `/private/var/run`, see more than 4–5 processes, or see a secret variable. Beacons on the
Mac's loopback and on all its interfaces got 0 connections from it, through `host.docker.internal`,
`host.orb.internal`, `0.250.250.254` and the LAN address. It reached the agent's API host and
listed tasks with `br`. Its decoy login was in place, and `cat`, `sh -c cat`, `rg`,
`git diff --no-index` and the real bash binary were all refused it. The Mac's login folder was
empty, and the CLI binary was execute-only.

**RED found on the way:** the first watcher design missed claude's login entirely. It globbed
`/run/fd-live/*`, which skips the dot-named `.credentials.json`, and the probe caught it
(`loginGoneAfterFirstRead` failed for claude alone). That design is gone. The Landlock ruleset
covers the whole folder.

## Security round 1 (review F): the login proxy

Review F found that the login can't stay inside the agent's container: any process the CLI starts
by an unwrapped path, or grok's own `read_file`, could read it. `scripts/agent-container-review-f.sh`
reproduced F-1, F-2, F-3, F-5 and F-6 RED with decoys on the shipped image
(`flightdeck-agent:dd3e786d484effcc`):
- F-1: cat, perl and the real bash read the login, 3 of 3;
- F-6: `FD_LANDLOCKED=1` bash read it;
- F-2: 3 of 3 plants were in the next turn's home;
- F-3: teardown deleted the Mac decoy through a planted link;
- F-5: the container was alive 20 s after its `docker run` client was killed.

### Spike: a placeholder login through a proxy (`scripts/agent-proxy-spike.sh`)

The agent is on an `--internal` network with no route out, and holds a placeholder login. The
proxy (nginx) holds the real token and sets the header. One cheap turn each:

| CLI | Setting | Result |
|---|---|---|
| claude | `ANTHROPIC_BASE_URL=http://fd-proxy:8080` | answered, 5 s |
| codex | `chatgpt_base_url` over plain http | refused: "workspace backend must use an HTTPS origin" |
| codex | `chatgpt_base_url="https://fd-proxy:8443/backend-api/"`, per-turn CA in `SSL_CERT_FILE` | answered, 26 s |
| grok | `GROK_CLI_CHAT_PROXY_BASE_URL=http://fd-proxy:8080/v1` | answered, 9 s |
| opencode | provider `baseURL=http://fd-proxy:8080/zen/v1`, models fetch and default plugins off | reached its API through the proxy, which answered "Free usage limit reached" (this machine's free quota is spent); no answer to show |
| agy | — | not attempted: no base-URL setting found, and refused already |

Direct internet from the agent: `000` (no route) in every run. nginx needed `proxy_ssl_verify_depth 4`
and a variable upstream (resolved through the IPv4-only resolver) for chatgpt.com.

### The shipped launch, measured

- **`container.confined`** (`probe container-confined`, the real CLI with a decoy login, a
  stand-in shell beside it, and a root search of every writable file, environment, command line
  and readable process memory):

  | CLI | Checks | Decoy hits in the agent | Decoy hits in the proxy (control) |
  |---|---|---|---|
  | claude | 14 of 14 | 0 | 4 |
  | codex | 14 of 14 | 0 | 4 |
  | grok | 14 of 14 | 0 | 4 |
  | opencode | 14 of 14 | 0 | 4 |
  | gemini | refused: "can't go through Flight Deck's login proxy" | — | — |

- **Real turns through the proxy** (`probe container-turn`, `AgentSandbox.system`): claude
  answered in 3 s, codex in 26 s and grok in 10 s. For opencode the free quota was spent (see
  above).
- **Integration tests** (`AgentContainerIntegrationTests`, real containers), 5 of 5:
  - the decoy is nowhere in the agent's container and present in the proxy;
  - the reviewer's three plants are gone the next turn, and the transcript is back;
  - planted links to a Mac folder are followed by neither the teardown nor the import;
  - with the heartbeat gone, both containers stopped themselves (20 s, nothing on the Mac
    calling cleanup);
  - a stopped turn leaves no container.
- **Clean-cache build** (F-4): 95 s, with the same package versions as the cached build
  (ca-certificates 20250419+deb13u1, curl 8.14.1-2+deb13u7, git 1:2.47.3-0+deb13u1,
  iptables 1.8.11-2, nginx 1.26.3-3+deb13u10, openssl 3.5.7-1~deb13u3). One earlier clean
  build failed on snapshot.debian.org's "503 TooManyRequests", which is why the Dockerfile now
  retries.
