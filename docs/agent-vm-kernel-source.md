# The agent VM's Linux kernel: source (GPL-2.0)

On macOS 26 and later, Flight Deck runs its planning agents in Linux micro-VMs (Apple's
Containerization framework). The VM boots a Linux kernel that Flight Deck downloads on first use.
It is never part of the app bundle.

The Linux kernel is licensed under the GNU General Public License, version 2. This page is the
offer of its complete corresponding source.

## What the kernel is

- **Version.** Linux 6.18.5, the release Apple's Containerization 0.54.0 names (`kernel/Makefile`,
  `KSOURCE`).
- **Configuration.** Containerization's own `kernel/config-arm64` at tag 0.54.0, unchanged:
  <https://github.com/apple/containerization/blob/0.54.0/kernel/config-arm64>.
- **How it is built.** The `kernel` job of
  [`.github/workflows/agent-image.yml`](../.github/workflows/agent-image.yml): `olddefconfig`, then
  `make Image` for arm64, as Containerization's `kernel/build.sh` does, with
  `LOCALVERSION=-cz-0.54.0`.

## Where the source is

- The workflow publishes three files together as one artifact on GitHub Container Registry,
  `ghcr.io/nateabele/flight-deck/agent-kernel:6.18.5-cz0.54.0`:
  - the kernel;
  - the exact source tarball it was built from, `linux-6.18.5.tar.xz`, checked against
    kernel.org's published sha256;
  - the configuration, `config-arm64`.
- `oras pull ghcr.io/nateabele/flight-deck/agent-kernel:6.18.5-cz0.54.0` fetches all three.
- The same source is also at kernel.org:
  <https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-6.18.5.tar.xz>.

The kernel's sha256 is pinned in `Sources/IntakeKit/AgentContainer/AgentVMPins.swift`
(`kernelSHA256`). Flight Deck checks every download against that pin before using it.
