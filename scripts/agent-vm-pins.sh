#!/bin/bash
# Pins Flight Deck to what .github/workflows/agent-image.yml published (planning v2 wave 2,
# stream H): writes the agent image's digest and the kernel's sha256 into
# Sources/IntakeKit/AgentContainer/AgentVMPins.swift.
#
#   scripts/agent-vm-pins.sh <workflow run id>
#   scripts/agent-vm-pins.sh --image sha256:<64 hex> --kernel <64 hex>
#
# From a run (review H-4): the run must be this workflow's, on master, by `push` or
# `workflow_dispatch`, and successful. Each pin is read from its own step's output alone: the
# image job's "Print the digest" step and the kernel job's "Push the kernel, its source and its
# configuration" step. A `FD_PIN` line anywhere else in the log is ignored. Then each is checked
# against GHCR, anonymously: the image's manifest and the kernel's blob must exist there.
# Every value is checked for shape before anything is written; the commit is yours.
# FD_PINS_FILE names another file to write (tests).
set -euo pipefail
cd "$(dirname "$0")/.."
pins=${FD_PINS_FILE:-Sources/IntakeKit/AgentContainer/AgentVMPins.swift}
image_repo=nateabele/flight-deck/agent
kernel_repo=nateabele/flight-deck/agent-kernel
image="" kernel=""
fail() { echo "agent-vm-pins: $*" >&2; exit 1; }

# One pin from one step of one job: the log's lines are `<job>\t<step>\t<time> <text>`.
from_step() {  # $1 run, $2 job name, $3 step name, $4 kind
  local id
  id=$(timeout 60 gh run view "$1" --json jobs --jq ".jobs[] | select(.name == \"$2\") | .databaseId" </dev/null)
  [ -n "$id" ] || fail "run $1 has no job named $2"
  timeout 120 gh run view "$1" --log --job "$id" </dev/null \
    | awk -F'\t' -v step="$3" '$2 == step' \
    | sed -n "s/^.*[0-9]Z FD_PIN $4 \([^ ]*\)$/\1/p" | sort -u
}

if [ "${1:-}" != "" ] && [[ "$1" != --* ]]; then
  run=$1
  meta=$(timeout 60 gh run view "$run" --json workflowName,headBranch,event,conclusion \
           --jq '[.workflowName, .headBranch, .event, .conclusion] | join(" ")' </dev/null)
  [[ "$meta" == "Agent VM image and kernel master "* ]] || fail "run $run is not this workflow on master ($meta)"
  [[ "$meta" == *" push success" || "$meta" == *" workflow_dispatch success" ]] || fail "run $run is not a successful push or dispatch ($meta)"
  image=$(from_step "$run" image "Print the digest" image)
  kernel=$(from_step "$run" kernel "Push the kernel, its source and its configuration" kernel)
  [ "$(printf '%s\n' "$image" | grep -c .)" -le 1 ] || fail "the image step printed more than one digest"
  [ "$(printf '%s\n' "$kernel" | grep -c .)" -le 1 ] || fail "the kernel step printed more than one sha256"
else
  while [ $# -gt 0 ]; do
    case "$1" in
      --image) image=$2; shift 2 ;;
      --kernel) kernel=$2; shift 2 ;;
      *) echo "usage: $0 <run id> | --image sha256:<hex> --kernel <hex>" >&2; exit 2 ;;
    esac
  done
fi
[ -n "$image$kernel" ] || fail "no FD_PIN lines found in the publishing steps"

# Present on GHCR, in Flight Deck's own repositories, read anonymously as Flight Deck reads them.
on_ghcr() {  # $1 repository, $2 manifests|blobs, $3 digest
  local token code
  token=$(timeout 60 curl -fsS "https://ghcr.io/token?scope=repository:$1:pull" </dev/null | sed -n 's/.*"token":"\([^"]*\)".*/\1/p')
  [ -n "$token" ] || return 1
  code=$(timeout 60 curl -sS -o /dev/null -w '%{http_code}' -I -H "Authorization: Bearer $token" \
           -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json' \
           "https://ghcr.io/v2/$1/$2/$3" </dev/null)
  [ "$code" = 200 ] || [ "$code" = 307 ]
}

if [ -n "$image" ]; then
  [[ "$image" =~ ^sha256:[0-9a-f]{64}$ ]] || fail "not an image digest: $image"
  on_ghcr "$image_repo" manifests "$image" || fail "$image is not on ghcr.io/$image_repo"
  sed -i '' -E "s|^(    public static let imageDigest = ).*|\1\"$image\"|" "$pins"
  echo "image  $image"
fi
if [ -n "$kernel" ]; then
  [[ "$kernel" =~ ^[0-9a-f]{64}$ ]] || fail "not a sha256: $kernel"
  on_ghcr "$kernel_repo" blobs "sha256:$kernel" || fail "sha256:$kernel is not on ghcr.io/$kernel_repo"
  sed -i '' -E "s|^(    public static let kernelSHA256 = ).*|\1\"$kernel\"|" "$pins"
  echo "kernel $kernel"
fi
rg -n 'static let (imageDigest|kernelSHA256) =' "$pins"
