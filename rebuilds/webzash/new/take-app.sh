#!/usr/bin/env bash
# take-app.sh [checkout] — copies the rebuild's committed state into new/app.
# The rebuild grows in a repository of its own, because the factory needs one it may branch and
# merge at will. This copy is what this repository keeps, and what lab.sh build-new uses.
set -euo pipefail
src=$(cd "${1:-${NEW:-/home/user/rebuild/webzash-next}}" && pwd); cd "$(dirname "$0")"
rm -rf app; mkdir app
git -C "$src" archive HEAD | tar x -C app --exclude=.beads
git -C "$src" log -1 --format='%H %cI' > app.commit
echo "new/app is $(cut -c1-10 app.commit), $(find app -type f | wc -l) files"
