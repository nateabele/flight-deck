#!/usr/bin/env bash
# The swarm's landing gate: always bench 6, always a fresh container, because the landing folder is
# made anew each time and a mount of the old one would go on serving deleted files.
docker rm -f wz6new-app-1 >/dev/null 2>&1
BENCH=6 ./gate.sh
