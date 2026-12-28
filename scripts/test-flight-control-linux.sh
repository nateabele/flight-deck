#!/usr/bin/env bash
# scripts/test-flight-control-linux.sh: Flight Control on Linux (Packages/FlightControlLinux), in swift:6.3-noble.
# Builds the package, runs the app's own planning, swarm and landing tests that build there, makes the static
# fd-factory, and runs a small project from an intent to main with it. Ends with "FLIGHT CONTROL LINUX PASS".
#
# A test that is named in Tests/fails-on-linux.txt, with why, may fail. Any other failure is one, and so is a
# class that crashes. Each class has a process of its own, so a crash hides no other class.
#
#   FD_BR=/path/to/br    a Linux br, needed
#   FD_TEST_FILTER=A,B   only these test classes: no static build and no small project
#   FD_CONTAINER=name    use this running container, which has this checkout at the same path, and make none
set -euo pipefail
cd "$(dirname "$0")/.."
root=$PWD package=$PWD/Packages/FlightControlLinux
br=${FD_BR:?set FD_BR to a br that runs on Linux}
work=$(mktemp -d)
made=
trap '[ -z "$made" ] || docker rm -f "$made" > /dev/null; rm -rf "$work"' EXIT

if [ -n "${FD_CONTAINER:-}" ]; then
    container=$FD_CONTAINER
else
    # init: the gate tests leave processes to it, and look whether they are gone.
    container=$(docker run -d --rm --init -v "$root:$root" swift:6.3-noble sleep infinity)
    made=$container
fi
docker exec "$container" bash -c '
    set -e
    command -v python3 zsh fish rg sqlite3 > /dev/null || { apt-get update -q; apt-get install -qy python3 zsh fish ripgrep sqlite3; } > /dev/null
    # As on a Mac: sh is bash, and the temporary folder is behind a link to /private.
    ln -sf bash /bin/sh
    mkdir -p -m 1777 /private /private/tmp; [ -L /fdtmp ] || ln -s /private/tmp /fdtmp
    mkdir -p /opt/fd-test /tmp/home; chown ubuntu /tmp/home'
docker cp -q "$br" "$container:/opt/fd-test/br"
docker exec "$container" chmod 755 /opt/fd-test/br
# A plain user: root may write where the tests say that nobody can.
as_user() {
    docker exec -u ubuntu -e HOME=/tmp/home -e TMPDIR=/fdtmp/ -e PATH=/opt/fd-test:/usr/local/bin:/usr/bin:/bin -w "$package" "$container" "$@"
}

docker exec -w "$package" "$container" swift build --build-tests
bin=.build/debug tests=.build/debug/FlightControlLinuxPackageTests.xctest
# The files that Xcode puts in the test bundle.
ln -sfn "$root/Tests/FlightDeckTests/Fixtures" "$package/$bin/Fixtures"
ln -sfn "$root/Sources/IntakeKit/AgentContainer/Dockerfile" "$package/$bin/Dockerfile"

as_user "$tests" --list-tests > "$work/list"
classes=$(grep -oE '^[A-Za-z]+\.[A-Za-z0-9]+/' "$work/list" | tr -d / | sort -u)
[ -z "${FD_TEST_FILTER:-}" ] || classes=$(grep -E "\.(${FD_TEST_FILTER//,/|})$" <<< "$classes")
crashed=()
for class in $classes; do
    as_user timeout 1200 "$tests" "$class" > "$work/one" 2>&1 || true
    cat "$work/one" >> "$work/all"
    # The last line of a run that came to its end.
    grep -aq '^	 Executed .* tests\{0,1\},' "$work/one" || crashed+=("$class")
done
ended() { { grep -aoE "^Test Case '[^']+' $1 \(" "$work/all" || true; } | cut -d"'" -f2 | sort -u; }
ended passed > "$work/passed"; ended failed > "$work/failed"; ended skipped > "$work/skipped"
awk '/^[^#]/ {print $1}' "$package/Tests/fails-on-linux.txt" | sort -u > "$work/known"
comm -23 "$work/failed" "$work/known" > "$work/new"
echo "tests: $(cat "$work/passed" "$work/failed" "$work/skipped" | wc -l) run, $(wc -l < "$work/passed") passed," \
    "$(wc -l < "$work/failed") failed ($(comm -12 "$work/failed" "$work/known" | wc -l) of them named in fails-on-linux.txt), $(wc -l < "$work/skipped") skipped"
grep -aoE 'Test skipped - .*' "$work/all" | sort | uniq -c | sort -rn || true
if [ -n "${FD_KEEP_LOG:-}" ]; then cp "$work/all" "$FD_KEEP_LOG"; fi
if [ "$(comm -12 "$work/passed" "$work/known" | wc -l)" -gt 0 ]; then echo "named, but passed:"; comm -12 "$work/passed" "$work/known"; fi
if [ -s "$work/new" ] || [ ${#crashed[@]} -gt 0 ]; then
    [ ${#crashed[@]} -eq 0 ] || echo "did not come to an end: ${crashed[*]}"
    while read -r name; do echo "FAILED $name"; grep -aF "error: $name " "$work/all" | head -n 3; done < "$work/new"
    exit 1
fi
[ -z "${FD_TEST_FILTER:-}" ] || exit 0

docker exec -w "$package" "$container" swift build -c release --static-swift-stdlib --product fd-factory
as_user Tests/EndToEnd/run.sh .build/release/fd-factory /opt/fd-test/br
echo "FLIGHT CONTROL LINUX PASS"
