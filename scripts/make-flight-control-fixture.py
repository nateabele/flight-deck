#!/usr/bin/env python3
"""Builds the fixture backend SwarmUITests drives (L3-S Task 14).

Run by scripts/test-ui-flight-control.sh, never by the UI test: its bundle is sandboxed and cannot
write anywhere the app can read (see scripts/make-screenshot-fixture.py, which hit the same wall).
FixtureBackendTests runs it too.

<root>/
  project/             the Flight Control project, a git repository; .beads/beads.db is touched on every br write
  bin/br               a stub over <root>/state.json
  shell                the stub agent every tab runs instead of the login shell
  status/ projects/    claude's status registry and transcripts, read in place of ~/.claude
  sessions.json        one project with one plain tab (--seeded: plus a handed-off pair)
  state/               the swarms root (--seeded: a paused swarm with a hand-off; otherwise: the plain tab's
                       lock on the file the contested task edits)
  swarm-deps.json      fixture routing and pool slots
  contested-task       the task whose agent edits that file
  edits/               its request, and the app's answer (FlightControlFixtureBackend.answerEdits)
  stub.log             every stub's actions
"""
import hashlib
import json
import os
import shutil
import stat
import subprocess
import sys
import time
import uuid

CONTESTED_FILE = "Sources/Foo.swift"
AT = "2026-10-04T18:00:00Z"


def block(kind="tests"):
    return {"v": 1, "kind": kind, "harness": "claude", "model": "opus", "knobs": {}, "pool": "claude-local",
            "source": {"by": "rule", "reason": "fixture routing", "at": AT}, "pinned": False, "host": None}


def context(kind="tests"):
    return json.dumps({"flight_deck": {"execution": block(kind)}}, sort_keys=True)


TASKS = {
    "fx-a": {"title": "Add the parser tests", "priority": 1, "description": "Cover the parser.",
             "acceptance": "- tests pass"},
    "fx-b": {"title": "Edit Sources/Foo.swift", "priority": 2, "description": "Change Foo.",
             "acceptance": "- Foo changed"},
    "fx-c": {"title": "Write the changelog", "priority": 3, "description": "Note the change.",
             "acceptance": "- changelog updated"},
}

BR = r'''#!/usr/bin/env python3
import fcntl, json, os, sys, time
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

def opt(argv, name):
    if name in argv:
        i = argv.index(name)
        if i + 1 < len(argv):
            return argv[i + 1]
    return None

def row(tid, t):
    r = {"id": tid, "title": t["title"], "status": t["status"], "priority": t["priority"],
         "issue_type": "task", "assignee": t.get("assignee")}
    if t.get("agent_context"):
        r["agent_context"] = t["agent_context"]
    return r

def run(state, argv):
    tasks = state["tasks"]
    cmd = argv[0] if argv else ""
    if cmd == "ready":
        return json.dumps([row(i, t) for i, t in tasks.items() if t["status"] == "open" and not t.get("assignee")]), 0, False
    if cmd == "scheduler":
        recs = [{"rank": n + 1, "issue": {"id": i}} for n, i in enumerate(state["order"])]
        return json.dumps({"schema": "br.scheduler.v1", "recommendations": recs}), 0, False
    if cmd == "list":
        status = opt(argv, "--status")
        rows = [row(i, t) for i, t in tasks.items() if status is None or t["status"] == status]
        return json.dumps({"issues": rows, "total": len(rows), "limit": 0, "offset": 0, "has_more": False}), 0, False
    if cmd == "graph":
        return json.dumps({"components": [], "total_nodes": 0, "total_components": 0}), 0, False
    if cmd == "show" and len(argv) > 1 and argv[1] in tasks:
        t = tasks[argv[1]]
        r = row(argv[1], t)
        r["description"] = t.get("description", "")
        r["acceptance_criteria"] = t.get("acceptance", "")
        return json.dumps([r]), 0, False
    if cmd == "update" and len(argv) > 1 and argv[1] in tasks:
        t = tasks[argv[1]]
        if "--claim" in argv:
            actor = opt(argv, "--actor")
            if t.get("assignee") and t["assignee"] != actor:
                return json.dumps({"error": {"code": "VALIDATION_FAILED", "message": "already claimed", "retryable": True}}), 1, False
            t["assignee"] = actor
            t["status"] = "in_progress"
            return "{}", 0, True
        if opt(argv, "--status") is not None:
            t["status"] = opt(argv, "--status")
        if "--assignee" in argv:
            t["assignee"] = opt(argv, "--assignee") or None
        if opt(argv, "--agent-context") is not None:
            t["agent_context"] = opt(argv, "--agent-context")
        return "{}", 0, True
    if cmd == "close" and len(argv) > 1 and argv[1] in tasks:
        tasks[argv[1]]["status"] = "closed"
        return "{}", 0, True
    return "{}", 0, False

def main(argv):
    with open(os.path.join(ROOT, "state.json"), "r+") as f:
        fcntl.flock(f, fcntl.LOCK_EX)
        state = json.load(f)
        out, code, wrote = run(state, argv)
        if wrote:
            f.seek(0); f.truncate(); json.dump(state, f)
    if wrote:
        db = os.path.join(ROOT, "project/.beads/beads.db")
        with open(db, "a"):
            pass
        os.utime(db, None)   # the Observe watcher repolls on this mtime
    with open(os.path.join(ROOT, "stub.log"), "a") as log:
        log.write("%s br %s -> %d\n" % (time.strftime("%H:%M:%S"), " ".join(argv), code))
    print(out)
    return code

sys.exit(main(sys.argv[1:]))
'''

SHELL = r'''#!/bin/bash
# The stub agent every fixture tab runs in place of the login shell. It draws claude's composer
# box (a rule, a ❯ line, a rule — ClaudeTextChannel.isComposerBox), reports a claude status file,
# echoes each prompt, and closes its task through the stub br. For the contested task it first asks
# to edit a file that another tab has locked, as an agent's edit hook does, and stops when it is refused.
DIR="$(cd "$(dirname "$0")" && pwd)"
LOG="$DIR/stub.log"
stty dsusp undef 2>/dev/null || true   # ^Y yanks in claude; on BSD it is delayed-suspend
IFS= read -r LAUNCH                    # the claude launch/resume line FD types as initial input
SID=$(printf '%s' "$LAUNCH" | sed -nE 's/.*(--session-id|--resume) ([0-9a-f-]{36}).*/\2/p' | head -1)
echo "$(date +%T) agent $$ ${AGENT_NAME:-?} sid=$SID" >> "$LOG"
mkdir -p "$DIR/status"
status() {
  printf '{"pid":%d,"sessionId":"%s","status":"%s","startedAt":%s000,"cwd":"%s","procStart":"Mon Oct  5 09:00:00 2026"}' \
    $$ "$SID" "$1" "$(date +%s)" "$PWD" > "$DIR/status/$$.json.tmp" && mv "$DIR/status/$$.json.tmp" "$DIR/status/$$.json"
}
W=$(tput cols 2>/dev/null || echo 80); case "$W" in ''|*[!0-9]*) W=80;; esac
RULE=$(printf '─%.0s' $(seq 1 "$W"))
# Whether the app lets this agent edit the file; $REFUSAL is what it said. "unmanaged" is not a no:
# the app has not read the project's checkout yet.
edit() {
  local ask="$DIR/edits/${AGENT_NAME:-?}" answer
  for _ in $(seq 1 10); do
    rm -f "$ask.reply"
    printf '%s' "$1" > "$ask.tmp" && mv "$ask.tmp" "$ask"
    for _ in $(seq 1 20); do [ -f "$ask.reply" ] && break; sleep 0.25; done
    answer=$(cat "$ask.reply" 2>/dev/null)
    echo "$(date +%T) agent ${AGENT_NAME:-?} edit $1 -> ${answer%%$'\n'*}" >> "$LOG"
    case "$answer" in
      ok*) return 0 ;;
      held*) REFUSAL=${answer#*$'\n'}; return 1 ;;
    esac
    sleep 1
  done
  REFUSAL="no answer"; return 1
}
box() { printf '%s\n❯ \n%s\n' "$RULE" "$RULE"; printf '\033[2A\033[2C'; }
status idle; box
while IFS= read -r FIRST; do
  TEXT="$FIRST"
  while IFS= read -r -t 0.5 MORE; do TEXT="$TEXT"$'\n'"$MORE"; done
  printf '\n'
  # FD clears the composer first (ctrl-E ctrl-U as kitty CSI-u: ESC[5;5u ESC[21;5u) and may wrap
  # the text in bracketed-paste markers, so the first line arrives with escapes in front of it.
  # Strip CSI sequences, then any stray control byte but newline, before matching anything.
  ESC=$(printf '\033')
  TEXT=$(printf '%s' "$TEXT" | sed -E "s/${ESC}\[[0-9;?]*[A-Za-z~]//g" | tr -d '\000-\011\013-\037')
  echo "$(date +%T) agent ${AGENT_NAME:-?} prompt: ${TEXT%%$'\n'*}" >> "$LOG"
  case "$TEXT" in
    /clear*|/new*) printf '\033[2J\033[H'; status idle; box; continue ;;
  esac
  TASK=$(printf '%s' "$TEXT" | sed -nE 's/.*Your task is ([^:]+):.*/\1/p' | head -1)
  status busy
  printf '⏺ %s\n' "${TEXT%%$'\n'*}"
  if [ -n "$TASK" ]; then
    sleep 2
    if [ "$TASK" = "$(cat "$DIR/contested-task" 2>/dev/null)" ] && ! edit "$DIR/project/CONTESTED_FILE"; then
      printf 'edit refused: %s\n' "$REFUSAL"
    else
      "$DIR/bin/br" close "$TASK" >/dev/null
      printf 'closed %s\n' "$TASK"
    fi
  fi
  status idle; box
done
'''.replace("CONTESTED_FILE", CONTESTED_FILE)


def write_executable(path, body):
    with open(path, "w") as handle:
        handle.write(body)
    os.chmod(path, os.stat(path).st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)


def session(sid, title, cwd, agent=None):
    s = {"id": sid, "title": title, "workingDirectory": cwd, "transcriptDirectory": cwd,
         "pinnedConversationID": sid, "activity": "idle", "unread": False}
    if agent:
        s["flywheelAgentName"] = agent
    return s


def make_checkout(project):
    """A lock is on a path in a git checkout. Nothing of this Mac's own git settings or hooks."""
    env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
    env.update(GIT_CONFIG_GLOBAL="/dev/null", GIT_CONFIG_NOSYSTEM="1")
    subprocess.run(["git", "init", "-q", "--template=", project], check=True, env=env)
    os.makedirs(os.path.dirname(os.path.join(project, CONTESTED_FILE)))
    open(os.path.join(project, CONTESTED_FILE), "w").close()


def lock(root, project, holder):
    """`holder`'s own lock on the contested file, as the app saves it (LockStore): its dates count from 2001.
    Taken by hand, so that nothing but its tab's end frees it."""
    at = time.time() - 978307200
    entry = {"resource": CONTESTED_FILE, "mode": "exclusive", "since": at, "touchedAt": at, "sawDirty": False, "byHand": True,
             "holder": {"session": holder["id"], "agentName": holder["title"], "lane": "main"}}
    os.makedirs(os.path.join(root, "state/locks"))
    name = hashlib.sha256(project.encode()).hexdigest()[:16] + ".json"
    with open(os.path.join(root, "state/locks", name), "w") as handle:
        json.dump({"v": 1, "project": project, "locks": [entry]}, handle)


def main(root, seeded):
    if os.path.exists(root):
        real = os.path.realpath(root)
        safe = ("/DerivedData/", "/tmp/", "/private/tmp/", "/var/folders/", "/.fd-l3s-fixture.")
        if not any(marker in real + "/" for marker in safe):
            sys.exit("refusing to delete %s: not under DerivedData or a temp directory" % real)
        shutil.rmtree(root)
    project = os.path.join(root, "project")
    for d in ("bin", "status", "projects", "state", "edits", "project/.beads"):
        os.makedirs(os.path.join(root, d))
    make_checkout(project)
    open(os.path.join(project, ".beads/beads.db"), "w").close()
    with open(os.path.join(project, "AGENTS.md"), "w") as handle:
        handle.write("# Fixture project\n")

    tasks = {}
    for tid, t in TASKS.items():
        tasks[tid] = dict(t, status="open", assignee=None, agent_context=context())
    state = {"tasks": tasks, "order": list(TASKS)}

    sessions = [session(str(uuid.uuid4()), "planning", project)]
    if seeded:
        old, new = str(uuid.uuid4()), str(uuid.uuid4())
        sessions += [session(old, "swarm old", project, "BlueLake"), session(new, "swarm new", project, "GreenFox")]
        tasks["fx-a"]["status"] = "in_progress"
        tasks["fx-a"]["assignee"] = "GreenFox"

        def agent(sid, name, st, task, frm=None, to=None):
            a = {"session": sid, "agentName": name, "config": "claude|opus||claude-local", "block": context(),
                 "state": st, "excludedFromReuse": False, "stateSince": AT}
            # Its prompt arrived: without a sign of a turn, the app takes the task back as never started.
            if task: a.update(task=task, turnSeen=True)
            if st == "handedOff": a["lastTask"] = "fx-a"
            if frm: a["handedOffFrom"] = frm
            if to: a["handedOffTo"] = to
            return a
        swarm = {"id": str(uuid.uuid4()), "project": project, "cap": 2, "poolCaps": {}, "filter": {"allReady": True},
                 "state": "paused", "createdAt": AT, "waiting": [], "unroutable": [], "spawnFailures": {},
                 "agents": [agent(old, "BlueLake", "handedOff", None, to=new),
                            agent(new, "GreenFox", "working", "fx-a", frm=old)]}
        with open(os.path.join(root, "state/swarms.json"), "w") as handle:
            json.dump({"v": 1, "swarms": [swarm]}, handle)
    else:
        lock(root, project, sessions[0])

    with open(os.path.join(root, "state.json"), "w") as handle:
        json.dump(state, handle)
    with open(os.path.join(root, "sessions.json"), "w") as handle:
        json.dump({"sessions": sessions, "projects": [{"path": project, "isCollapsed": False}],
                   "selectedSessionID": sessions[0]["id"], "sessionCounter": len(sessions)}, handle)
    with open(os.path.join(root, "swarm-deps.json"), "w") as handle:
        json.dump({"pools": {"claude-local": 3}, "routing": {"harness": "claude", "model": "opus", "pool": "claude-local"}}, handle)

    with open(os.path.join(root, "contested-task"), "w") as handle:
        handle.write("fx-b")

    write_executable(os.path.join(root, "bin/br"), BR)
    write_executable(os.path.join(root, "shell"), SHELL)
    print("fixture at %s (%s)" % (root, "seeded" if seeded else "live"))


if __name__ == "__main__":
    main(sys.argv[1], "--seeded" in sys.argv[2:])
