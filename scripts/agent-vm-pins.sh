#!/bin/bash
# Pins Flight Deck to what .github/workflows/agent-image.yml published (planning v2 wave 2,
# stream H): writes the agent image's digest and the kernel's sha256 into
# Sources/IntakeKit/AgentContainer/AgentVMPins.swift.
#
#   scripts/agent-vm-pins.sh <workflow run id>          read both `FD_PIN` lines from the run's log (gh)
#   scripts/agent-vm-pins.sh --image sha256:<64 hex> --kernel <64 hex>
#
# Either value may be given alone. Each is checked for shape before anything is written; the
# commit is yours.
set -euo pipefail
cd "$(dirname "$0")/.."
pins=Sources/IntakeKit/AgentContainer/AgentVMPins.swift
image="" kernel=""
if [ "${1:-}" != "" ] && [[ "$1" != --* ]]; then
  log=$(timeout 120 gh run view "$1" --log </dev/null)
  image=$(printf '%s\n' "$log" | sed -n 's/.*FD_PIN image \(sha256:[0-9a-f]\{64\}\).*/\1/p' | tail -1)
  kernel=$(printf '%s\n' "$log" | sed -n 's/.*FD_PIN kernel \([0-9a-f]\{64\}\).*/\1/p' | tail -1)
else
  while [ $# -gt 0 ]; do
    case "$1" in
      --image) image=$2; shift 2 ;;
      --kernel) kernel=$2; shift 2 ;;
      *) echo "usage: $0 <run id> | --image sha256:<hex> --kernel <hex>" >&2; exit 2 ;;
    esac
  done
fi
[ -n "$image$kernel" ] || { echo "no FD_PIN lines found" >&2; exit 1; }
if [ -n "$image" ]; then
  [[ "$image" =~ ^sha256:[0-9a-f]{64}$ ]] || { echo "not an image digest: $image" >&2; exit 1; }
  sed -i '' -E "s|^(    public static let imageDigest = ).*|\1\"$image\"|" "$pins"
  echo "image  $image"
fi
if [ -n "$kernel" ]; then
  [[ "$kernel" =~ ^[0-9a-f]{64}$ ]] || { echo "not a sha256: $kernel" >&2; exit 1; }
  sed -i '' -E "s|^(    public static let kernelSHA256 = ).*|\1\"$kernel\"|" "$pins"
  echo "kernel $kernel"
fi
rg -n 'static let (imageDigest|kernelSHA256) =' "$pins"
