#!/bin/bash
# Prepares an agent-VM supply for tests and development (planning v2 wave 2, stream H), before
# anything is published: the agent image exported from local Docker as an OCI layout, and a
# kernel file, handed to the Debug helper's `prepare` (`FD_AGENT_IMAGE_LOCAL` and
# `FD_AGENT_KERNEL_LOCAL` in a Debug app do the same).
#
#   scripts/agent-vm-test-supply.sh WORKDIR [KERNEL]
#
# KERNEL defaults to stream G's pinned Kata kernel (scripts/agent-vm-spike.sh setup puts it at
# WORKDIR/vmlinux): Kata Containers 3.26.0's vmlinux.container, sha256 below. Tests only; the
# product's kernel is the one .github/workflows/agent-image.yml builds.
# Then: TEST_RUNNER_FD_AGENT_VM_SUPPLY=WORKDIR/supply FD_TEST_FILTER=AgentMicroVMIntegrationTests scripts/test-logic.sh
# Installs nothing system-wide; touches only Flight Deck's own image in Docker (read, never changed).
set -euo pipefail
work=${1:?usage: agent-vm-test-supply.sh WORKDIR [KERNEL]}
kernel=${2:-$work/vmlinux}
here=$(cd "$(dirname "$0")/.." && pwd)
helper=$here/DerivedData/Build/Products/Debug/flightdeck-agent-vm
kata_kernel_sha=63e2f3ba1904c0f944183516e31b4deac09c2042ce9bedf1f55d7c5e9440ff56

[ -x "$helper" ] || { echo "build first: FD_TEST_FILTER=AgentMicroVMTests scripts/test-logic.sh" >&2; exit 1; }
[ -f "$kernel" ] || { echo "no kernel at $kernel (scripts/agent-vm-spike.sh $work setup fetches G's)" >&2; exit 1; }
if [ "$kernel" = "$work/vmlinux" ]; then echo "$kata_kernel_sha  $kernel" | shasum -a 256 -c - >/dev/null; fi
tag=flightdeck-agent:$(shasum -a 256 "$here/Sources/IntakeKit/AgentContainer/Dockerfile" | cut -c1-16)
layout=$work/oci-$(echo "$tag" | cut -d: -f2)
if [ ! -f "$layout/index.json" ]; then
  mkdir -p "$layout"
  timeout 900 docker image inspect "$tag" </dev/null >/dev/null || { echo "build $tag first (a container turn builds it)" >&2; exit 1; }
  timeout 900 docker save "$tag" </dev/null | timeout 900 tar -xf - -C "$layout"
fi
timeout 1800 "$helper" prepare "$work/supply" --image-local "$layout" --kernel-local "$kernel" </dev/null
cat "$work/supply/status.json"; echo
