# Planning agents in Apple Containerization micro-VMs: spike findings (2026-11-04)

Stream G of planning v2 wave 2. The question: can Apple's Containerization framework (one Linux
micro-VM per turn, on Virtualization.framework) replace Docker/OrbStack as the runtime that
isolates headless planning agents (stream F)?

- Spike: `Packages/AgentVMSpike` (a standalone SwiftPM package; nothing in the app links it).
- Driver: `scripts/agent-vm-spike.sh WORKDIR [phase...]`.
- Raw results, one JSON line per run: `2026-11-04-agent-microvms-results.jsonl` (beside this file).
- Host: macOS 26.5.1 (25F80), Xcode 26.6, Swift 6.3.3, arm64, 18 cores, 128 GB. OrbStack with
  Docker 29.8.2 on the same Mac at the same time, with 43 other containers running.

## Recommendation: switch, with conditions

The isolation is better than F's, and it is simpler. Startup time is the same as Docker's. File
walks over the shared repo are about 10 times slower. The conditions are below.

**Isolation.** The VM has no network interface at all. Its one way out is a single vsock port,
relayed to a unix socket that the Flight Deck process serves.
- It can't reach the Mac's loopback, the LAN, Tailscale, or other host services. This holds by
  construction, not because of firewall rules.
- Docker's NEW-1 and F-5 go away. The VM dies with the Flight Deck process (measured with kill -9),
  so no heartbeat or watchdog is needed.

**Startup.** About 0.35 s to the first process, the same as `docker run`.

**Files.** A first `rg` over this repo takes about 4 s on 2 vCPUs. Docker on OrbStack takes
0.3–0.5 s.

**Conditions:**
1. **Repo walks.** Give the VM 4–8 vCPUs (with 8, `rg` takes 1.3 s), or hand it a cached
   per-HEAD ext4 snapshot of the repo (`rg` takes 0.75 s, then 0.07 s once warm). Otherwise
   accept 3–7 s for each full tree walk.
2. **Image supply.** Containerization can't build an image. Publish F's image prebuilt to a
   registry, and pull it by digest (`ImageStore.pull`). Users must not need Docker to get it.
3. **Kernel and init supply.** Pin the kernel and the vminit image by checksum. Ship them, or
   fetch them on first use.
4. **macOS 26 and later only.** Flight Deck targets macOS 14. On macOS 14 and 15, Docker stays the
   runtime, and with no runtime the agent is refused.
5. **Pin the framework exactly.** It is pre-1.0: source stability holds only within a minor
   version. Upgrades are deliberate.

## 1. Feasibility

| Item | Finding |
|---|---|
| Package | `apple/containerization` pinned `exact: "0.54.0"` (tag `baf212e5`). Builds with Xcode 26.6 / Swift 6.3.3 in release mode. Products used: `Containerization`, `ContainerizationOCI`, `ContainerizationEXT4`, `ContainerizationArchive`. The README requires macOS 26 and Xcode 26. |
| Entitlement | `com.apple.security.virtualization`, and nothing else. No `com.apple.vm.networking` is needed, because no vmnet is used. **Measured:** the same binary signed without it fails with `VZErrorDomain Code=2 "The process doesn't have the com.apple.security.virtualization entitlement"`. |
| Signing | Ad-hoc signing with the entitlement works for development. **Developer ID** works too: signed `Developer ID Application (ZM74LQ6QWG)`, `--options runtime` (hardened runtime) and `--timestamp`, the binary booted a VM and ran every CLI. No provisioning profile is needed. Not notarized in this spike. |
| Sandbox | No App Sandbox is needed. Flight Deck is unsandboxed with the hardened runtime, and that works. For production, add one key to `Sources/FlightDeck/FlightDeck.entitlements`. |
| Kernel | `vmlinux` 6.18.5 (`vmlinux.container` → `vmlinux-6.18.5-177`) from Kata Containers 3.26.0's static arm64 release (sandboxy's default). Uncompressed ARM64 Image: 16,151,040 bytes. **Licence: GPL-2.0** (shipping it means a source offer). The tarball is 478 MB, which is why first use is heavy: `https://github.com/kata-containers/kata-containers/releases/download/3.26.0/kata-static-3.26.0-arm64.tar.zst`, sha256 `83cf59d06ef66565338f78eb47c34a4885d8d79312178650efb5b2cdad357922`. The kernel's own sha256 is `63e2f3ba1904c0f944183516e31b4deac09c2042ce9bedf1f55d7c5e9440ff56`. Config: virtio-fs, vsock, ext4, overlay, seccomp, netfilter and user/pid/net namespaces are all built in; Landlock is not. Containerization tests against kernel 6.14.9 or later. Its own `kernel/` config can build a smaller one. |
| Init | `ghcr.io/apple/containerization/vminit:0.54.0` (index `sha256:ab76bf71fbedcbf67a54dc5f37b0acefd68b1ba090d93f752f8e27c9961a685c`). The tag must match the package version. It holds vminitd, a gRPC agent over vsock, and is Apache-2.0. It is turned into `initfs.ext4`: 512 MiB sparse, 171 MB allocated. The pull plus the build took 3.5 s. |
| Image | F's image (`flightdeck-agent:66949cb2697fc74d`, the sha of F's current Dockerfile) was exported with `docker save` as an OCI layout (614 MB of blobs) and loaded with `ImageStore.load` in 0.5 s. `EXT4Unpacker` turned it into a 6 GiB sparse ext4 (1.5 GB allocated) in 3.6 s, once. Each turn gets an APFS clonefile copy of that disk in 0.6 ms: a fresh, writable root per turn, which is F-2's fresh home for free. |

### Each CLI's `--version` in the VM (`versions` phase)

These are F's image unchanged, run as uid 1000 in the micro-VM:

| Tool | Output | Time |
|---|---|---|
| claude | 2.1.318 (Claude Code) | 45 ms |
| codex | codex-cli 0.166.0 | 72 ms |
| grok | grok 1.0.30 (04b7ffed98c6) | 48 ms |
| opencode | 1.18.34 | 352 ms |
| agy | 1.5.0 | 155 ms |
| br | br 0.6.0 | 40 ms |
| rg | ripgrep 15.2.0 | 16 ms |
| git | 2.47.3 | 16 ms |
| kernel | 6.18.5 | — |

## 2. Cost, measured live

How the runs were made:
- VM and Docker runs were interleaved one for one, so both saw the same load.
- Each "cold" VM run was a new host process: framework load, `ContainerManager`, rootfs clone, VM
  boot, first process.
- Each "warm" run was a later VM in the same process; the process's first run was dropped.
- The repo was this one (the main checkout, about 3,400 files), shared read-only at its Mac path.
- `rg -c TODO .` and `git log --oneline -200` each ran once per fresh VM or container, as the agent.

Docker used F-style flags: `--network none --user 1000 --cap-drop ALL --security-opt
no-new-privileges`, with the repo mounted `:ro`.

**Load average (1 min / 5 min / 15 min):**

| Phase | Start | End |
|---|---|---|
| Main bench | 44.07 / 79.48 / 94.25 | 34.84 / 65.00 / 85.45 |
| Docker `--cpus 2` | 34.84 | 25.84 |
| Re-run (second `rg`) | 140.63 | 174.30 |

Other sessions caused the load.

| Measure (ms unless noted) | VM cold, 2 vCPU (n=13) | VM warm, 2 vCPU (n=12) | VM warm, 8 vCPU (n=10) | Docker, all CPUs (n=12) | Docker `--cpus 2` (n=11) |
|---|---|---|---|---|---|
| Start to first process, median / p90 | **352 / 385** | **340 / 377** | 297 / 302 | **328 / 599** | 179 / 266 |
| … of which VM create (boot) / start | 292 / 49 | 286 / 52 | 229 / 58 | — | — |
| First `rg -c TODO .`, median / p90 | **4,535 / 7,465** | **3,886 / 5,123** | 1,324 / 1,591 | **492 / 1,113** | 332 / 423 |
| First `git log --oneline -200`, median / p90 | **230 / 357** | **241 / 263** | 140 / 177 | **97 / 180** | 69 / 74 |
| `claude --version`, median / p90 | 66 / 86 | 64 / 76 | 56 / 63 | 72 / 87 | 46 / 56 |
| Stop and remove, median / p90 | 66 / 80 | 63 / 76 | 46 / 55 | 220 / 661 | 137 / 258 |
| Host RSS of the VM process, idle | 265 / 266 MiB | 265 / 266 MiB | 272 / 272 MiB | n/a | n/a |
| Host RSS after rg, git and claude --version (1 GiB guest) | 1,060 / 1,064 MiB | 1,060 / 1,061 MiB | 1,031 / 1,041 MiB | n/a | n/a |
| Physical footprint, idle / after (median) | 206 / 677 MiB | 206 / 676 MiB | 212 / 674 MiB | n/a | n/a |

### What the table says

**Start: the same as Docker.** A micro-VM reaches its first process in about 0.35 s, whether it
is cold or warm. Docker took 0.18–0.33 s median, with a worse p90 (0.6 s) on the shared OrbStack
VM. Stopping a VM is faster than `docker rm -f`.

**Tree walks: about 10 times slower.**
- A first `rg` over the repo takes 3.9–4.5 s on 2 vCPUs, against 0.33–0.49 s in Docker.
- The guest page cache does not help: a second `rg` in the same VM took 6.6 s, against 0.62 s
  in Docker (6 runs each at load 140–174).
- So the cost is VZ's virtio-fs round trip on every stat and open, not a cold cache. More vCPUs
  hide it in parallel: 8 vCPUs gave 1.3 s.
- `git log` is about 2.4 times slower (230 against 97 ms), which doesn't matter.

**Mitigation measured** (`snapshot` command, 10 runs each): the repo's files as a read-only ext4
block device instead of virtio-fs.

| Variant | Build tar / ext4 | First `rg` | Second `rg` |
|---|---|---|---|
| tracked files (906 MB) | 9.4 s / 0.9 s | 754 ms (p90 1,057) | 71 ms (p90 93) |
| tracked plus untracked (962 MB) | 14.3 s / 1.2 s | 877 ms | 78 ms |

Built per turn, it costs more than it saves, because this repo tracks 906 MB. It pays off only
when it is cached per HEAD and reused across turns.

**Memory.** Each VM's host process holds what its guest has touched. Containerization 0.54 has no
memory balloon (no `balloon` anywhere in the source). So a 1 GiB guest that walks the repo
stays at about 1.06 GB RSS (677 MiB footprint) until it stops. Per-turn VMs keep this bounded.
Size the guest at 1–2 GiB.

For Docker, `docker stats` reported 96–460 KiB for the idle container. That is the container's
cgroup, not a host cost: OrbStack's one VM is shared by every container, so a per-container host
figure can't be separated (n/a in the table).

## 3. Isolation, measured (`probe`, `decoy`, `real` phases)

The agent ran as uid 1000 with no capabilities and `NoNewPrivs`.

The VM had:
- the repo shared read-only at its Mac path;
- a workspace and a draft folder shared read-write;
- no network interface;
- one relayed unix socket, `/run/fd-proxy.sock`, served by the spike's in-process proxy;
- a guest nginx (root) forwarding `127.0.0.1:8080` to that socket, for CLIs that need a TCP base
  URL.

Mac-side beacons listened on `127.0.0.1` and on `0.0.0.0`.

### From inside the VM

| Probe (as the agent) | Result |
|---|---|
| Identity | `uid=1000(agent)`, CapEff 0, CapBnd 0, NoNewPrivs 1, Seccomp 0 (see below) |
| Processes visible | 7: the init's `sleep`, the forwarder's 2 nginx and the probe's own shells. No Mac process. |
| Environment | `HOME HOME_ON_MAC PATH PWD SHLVL _` only (`HOME_ON_MAC` is the probe's own input) |
| `/Users` | `nate` → `Projects` only: the mount-point skeleton. The Mac home, `~/Library/Keychains` and `.ssh` don't exist. |
| `SSH_AUTH_SOCK`, sockets | unset. The only socket is `/run/fd-proxy.sock`. |
| Network interfaces | `lo` only. 0 IPv4 routes. |
| TCP to the Mac's LAN and Tailscale addresses, `192.168.64.1`, `10.0.2.2`, `172.17.0.1`, `1.1.1.1:443` | `Network is unreachable`, every port tried (the two beacons, 22, 4096, 5000, 7000) |
| `127.0.0.1:<beacon>` | `Connection refused`: that is the guest's own loopback. **Mac beacons: 0 connections**, both on loopback and on all interfaces. |
| DNS `example.com`, `curl https://api.anthropic.com` | no answer; `000` (curl 6) |
| vsock scan (3,140 targets: host CID 2 ports 1–2048, 0x10000000–+1023, 0x20000000–+63, the maximum; local CIDs 1 and 3 on vminitd's port 1024) | **One port connects**: `2:268435456`. A request sent there got `HTTP/1.1 403 Forbidden` from the host proxy, which logged it. vminitd's gRPC can't be reached from the container. |
| Proxy `POST /v1/messages` (allowed) | reached Anthropic, which returned 401 for the decoy |
| Proxy `GET /v1/models`, `GET /api/oauth/profile`, absolute URI `http://example.com/v1/messages` | 403 at the proxy (F's NEW-2 allow-list) |
| `su` | authentication failure |

### Mounts

| Probe | Result |
|---|---|
| Read the repo | yes |
| Write the repo as the agent | `Read-only file system`; nothing appeared on the Mac |
| Write the workspace and the draft | yes, and the draft file appeared on the Mac |
| Siblings of the repo | only `flight-deck` (the mount path skeleton) |
| A link the host made in the workspace, absolute to `~/.ssh` | resolved inside the guest: no such file |
| A link the host made in the workspace, `../../..` | resolved in the guest's skeleton (it showed only `scratchpad`), not the Mac's folder |
| A link the agent planted in the draft, to `~/.ssh` | created, and the Mac sees a real symlink to `/Users/me/.ssh` |

The planted link is F-3's class: any Mac-side code that touches agent-writable folders must keep
F's `SafeFiles` (`O_NOFOLLOW`, relative to a folder descriptor).

**Guest root with every capability** (the worst case: an agent that has escaped to VM root):
- `mount -o remount,rw` on the repo succeeded in the guest, but writing then failed with
  `Operation not permitted`.
- Mounting the virtio-fs device directly showed exactly the three shares. Writes worked on the two
  read-write shares and failed on the repo.
- Read-only is enforced by the host (`VZSharedDirectory(readOnly:)`), not by the guest's mount
  flags.

**Seccomp.** Containerization applies seccomp only through an OCI runtime (`runc`) in the guest
(`requireOCIRuntimeForSeccomp`). Without one the agent runs unfiltered. The VM is the boundary
here: a guest-kernel exploit reaches a VM that holds no secret and has no network.

### Network design

- **Host side:** the proxy runs in the Flight Deck process, on a unix socket (0600) in the user's
  temp folder. Containerization relays it into the guest over vsock (`UnixSocketConfiguration`,
  direction `.into`).
- **Guest side:** the VM has no NIC, so the proxy is the only reachable endpoint, by
  construction. There are no iptables rules to get wrong, and the proxy has no bridge address that
  another container could use (F's NEW-1).
- **The proxy:** it passes only the inference paths, rewrites `Host` and `Authorization`, forces
  `Connection: close` so every request is checked, and logs only the method and path of refusals.
- **The other way, not chosen:** `VmnetNetwork` gives the guest an IP and NAT. Sandboxy's README
  says that a guest on it can reach every host service bound to `0.0.0.0`. That is why it is not
  used.

### The turn (stream F's proxy approach)

The guest had a placeholder `~/.claude/.credentials.json` (`accessToken: "fd-placeholder"`) and
`ANTHROPIC_BASE_URL=http://127.0.0.1:8080`. The host proxy held the token.

The search ran as guest root with all capabilities, twice: 2 s into the turn while claude ran,
and again after. It covered every file on every guest filesystem except `/proc`, `/sys` and the
read-only repo (5,278 files). It also covered every process's `environ` and `cmdline` and all
readable process memory. It printed only sha256 hashes of `sk-ant-…`-shaped candidates, and the
host compared those hashes. As a control, a process held a string of the same shape in its
environment.

| Run | Answer | Proxy log | Token hits in VM (during / after) | Control hits |
|---|---|---|---|---|
| **real** (keychain login, haiku) | **"ok"**, exit 0, 3.4 s | `POST /v1/messages` forwarded, 0 refused | **0 / 0** | 2 (environ, memory) |
| decoy 1 | Anthropic: "401 OAuth access token is invalid" (the decoy reached it, so the header was injected) | 2 forwarded | 0 / 0 | 3 |
| decoy 2 | same, 2.9 s | 2 forwarded | 0 / 0 | 2 |

The real login was read from the keychain item for `CLAUDE_CONFIG_DIR`, as F's
`AgentLogin.claudeService` reads it. It stayed in the spike's memory and was never printed or
written. The plain `Claude Code-credentials` item had expired long ago; the suffixed one was live.

## 4. Lifecycle

**kill -9 of the host process** (`hold` phase, 3 tries). Each try left a guest loop running, then
killed the host process:

| Try | VM process gone after | Disk left behind |
|---|---|---|
| 1 | 8 ms | the rootfs clone and `store/containers/<id>` |
| 2 | 9 ms | same |
| 3 | 121 ms | same |

The VM can't outlive Flight Deck: Virtualization.framework stops a VM when its client goes away.
The disk leftovers need a sweep at launch, like F's `removeStaleTurnFolders`. They hold no secret:
the token is in host memory only, and a stale socket node in `/private/tmp` is all that remains.

**Concurrency** (`concurrent`): 512 MiB and 1 vCPU each, booted one after another from one
manager, then `claude --version` in all of them at once.

| VMs | Running | Boot each (median) | Parallel `claude --version` | Host RSS each | Total RSS | Footprint each |
|---|---|---|---|---|---|---|
| 10 | 10/10 | 244 ms | 120 ms | 397 MiB | 3.9 GiB | 323 MiB |
| 20 | 20/20 | 247 ms | 229 ms | 397 MiB | 7.8 GiB | 323 MiB |
| 40 | 40/40 | 347 ms (max 598) | 2.3 s | 397 MiB | 15.5 GiB | — |

The 40-VM run was at load 128–145 from other sessions. No limit was hit. Memory is the practical
cap: about 0.4 GiB per idle-ish agent, up to the guest size once it reads files. CPU is shared
across VMs as threads.

## 5. Production sketch

`AgentContainer` grows a second backend, `AgentMicroVM`, chosen first on macOS 26 and later. Docker
becomes optional, and `.absent` still refuses. Stream F's parts are reused as follows.

**F's proxy, moved into Flight Deck.**
- `AgentLogin.stage` is unchanged: it returns the token, the upstream, the allowed paths and the
  placeholders.
- An in-process `AgentProxy` (Network.framework TLS upstream) serves a per-turn unix socket.
- The guest forwarder needs a TLS listener on 8443 with a per-turn CA, for codex. The host can
  mint the CA in memory and put only `ca.pem` into the guest.
- The upstream checks from `fd-proxy-init` move into Swift: one host, the path allow-list,
  `Host`/`Authorization` rewritten, nothing logged but refusals.

**F's image.** `Dockerfile` stays the source of truth. It is published prebuilt, by digest, and
pulled by `ImageStore`. Unpack it once to a base ext4, and clonefile that per turn.

**F's path allow-lists.**
- The repo is a read-only share at its Mac path; the workspace and draft are read-write shares.
- No other share exists, and read-only is host-enforced.
- Optional: a cached per-HEAD ext4 snapshot for the repo, if tree walks matter.

**F's fresh home.** The per-turn clonefile rootfs is fresh every turn. Seed the placeholder login
and the session files with `copyIn`. Copy `FD_SESSION_PATHS` out with `copyOut`, or through a
read-write `fd-out` share, and keep F's `SafeFiles` for the import (planted links are real links
on the Mac).

**F's transcript store.** Unchanged.

**F's probes.**
- `container.confined` becomes `vm.confined`, with the same checks: the decoy search above, the
  vsock scan, the beacons and the read-only write test.
- The watchdog and heartbeat go away (kill -9 measured).
- Add a launch sweep of `turns/*.ext4`, `containers/*` and stale sockets.

**Supply.**
- Kernel: pinned by sha256, fetched once (or built from Containerization's `kernel/` config and
  hosted by us, to avoid the 478 MB Kata tarball). It is GPL-2.0, so we owe a source offer if we
  ship it.
- vminit: pinned to the package version and fetched once. Its 171 MB `initfs.ext4` is cached.

**Entitlement.** Add `com.apple.security.virtualization`. Developer ID with the hardened runtime
works.

## Rulings

- Ruling: the VM gets no network interface, and its only egress is a relayed unix socket.
  — Why: it meets "reach only the proxy" by construction. vmnet NAT exposes host services bound to
  `0.0.0.0` (sandboxy's own caveat).
  — Cost if wrong: CLIs that need a TCP or TLS endpoint need the in-guest forwarder, which is a
  root nginx in the guest.
- Ruling: "cold" means the first VM in a new host process; "warm" means a later VM in the same
  process.
  — Why: Flight Deck is long-running, so warm is the steady state. Cold covers the first turn
  after launch.
  — Cost if wrong: true cold-disk numbers (after a reboot) were not taken, because purging the
  page cache needs root and would disturb other sessions.
- Ruling: Docker's "cold" and "warm" are not split. The interleaved runs are cold per container
  on a warm OrbStack VM.
  — Why: restarting OrbStack would kill 43 containers that other sessions use.
  — Cost if wrong: Docker's first-turn-after-boot cost is unmeasured.
- Ruling: Docker memory per container is reported as not separable.
  — Why: OrbStack runs one shared VM, and `docker stats` reports the cgroup (KiB).
  — Cost if wrong: the memory comparison is one-sided.
- Ruling: the kernel is Kata 3.26.0's `vmlinux.container`, the default of Containerization's own
  sandboxy example.
  — Why: it is prebuilt, its checksum can be pinned, and its config was verified.
  — Cost if wrong: the 478 MB download on first use. A self-built kernel removes it.
- Ruling: the spike is a standalone package under `Packages/`, built by SwiftPM, not part of
  `project.yml`.
  — Why: the brief says to measure, not productize.
  — Cost if wrong: none. Nothing in the app links it.
- Ruling: no spec errata, ARCHITECTURE, HANDOFF or checklist edits, and no app tests.
  — Why: no app behaviour changed. This file is the stream's doc.
  — Cost if wrong: the docs gain a wave-2 errata once the switch is built.
- Ruling: real-token absence is shown by hashing `sk-ant-…`-shaped candidates in the guest and
  comparing them on the host.
  — Why: the token must never enter the VM, not even as a search pattern.
  — Cost if wrong: a token stored in another shape (base64, say) would be missed. The decoy run
  and the control check the method.

## Not measured, or open

- **Notarization** of a Developer ID build (signing and running were measured).
- **codex, grok and opencode turns through the in-process proxy.** Only claude ran. F measured
  codex's need for HTTPS, so the forwarder needs a TLS listener.
- **The arm64 kernel's own boot time against Containerization's minimal kernel config.** The
  boot is already about 0.25 s.
- **Long turns with the guest's page cache under memory pressure.** No balloon exists in 0.54.
