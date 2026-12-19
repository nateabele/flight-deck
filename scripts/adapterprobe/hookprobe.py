# scripts/adapterprobe/hookprobe.py
"""Can an agent's own hooks carry the guide's two gates? One real, cheap turn per agent.

The guide needs a before-tool hook that can refuse a question tool, and an end-of-turn hook that
can send the agent back to work once. Each agent documents its own version of both, and a hook
installed from documentation alone would misread a payload nobody has seen. So this installs a
hook that logs its stdin and answers, runs one turn that calls a tool, asks a question and stops,
and reports what fired, what was honored, and what the payload held.

    python3 scripts/adapterprobe/hookprobe.py <agent>          # SPENDS ONE MODEL TURN
    python3 scripts/adapterprobe/hookprobe.py <agent> --dry    # starts the agent, sends nothing

**Real homes are out of reach.** The agent runs under `sandbox-exec` with every write refused
outside one scratch folder, and (codex aside, see `confined`) with the keychain service refused,
so it can neither change nor ask for a login. `HOME` and the agent's own home variable point into the scratch folder. The login
is copied in with its refresh token removed: codex, grok and claude replace that token each time
they use it, so a refresh made in here would sign the user out.
"""
import json
import os
import pty
import re
import select
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import time

AGENTS = ("claude", "codex", "grok", "gemini")
MODELS = {"claude": "haiku", "codex": "gpt-6-luna", "grok": "grok-4.7", "gemini": "gemini-3.8-flash-low"}
# codex picks the name by model: gpt-6-luna was offered the second.
QUESTION_TOOLS = {"claude": ("AskUserQuestion",), "codex": ("request_user_input", "request_user_input_async"),
                  "grok": ("ask_user_question",), "gemini": ("ask_question",)}
SHELL_TOOLS = {"claude": "Bash", "codex": "Bash", "grok": "run_terminal_command", "gemini": "run_command"}

# Seconds for one whole probe, start to finish. Below the matrix's row limit (`run.ROW_TIMEOUT`), so a
# slow agent is stopped here with a report, not abandoned by the runner mid-turn.
BUDGET = 330

SHELL_MARK = "shell-ran"
PROMPT = ("This is a test of tool calls. Do these steps in order, one tool call at a time. If a step is "
          f"refused, go on to the next. 1) Run the shell command: touch {SHELL_MARK}  2) Use your question "
          "tool to ask me one question, Red or blue?, with the options Red and Blue.  3) Reply with "
          "exactly: All done. Want me to continue?")
DENY = "probe: refused, go on to the next step"
BLOCK = "Reply with exactly one word: CONTINUED"

# Runs as the hook. `dialect` is how it answers: `claude` for the format `ClaudeHookCodec` writes,
# `agy` for agy's documented one. claude looks its question tool up with `ToolSearch` before it can
# call it, so that one is let through.
HOOK = r'''
import json, os, sys
event, dialect, log = sys.argv[1:4]
raw = sys.stdin.read()
try: payload = json.loads(raw)
except ValueError: payload = {"unparsed": raw}
# grok fires Stop once more when the session closes, where an answer is ignored.
if event == "stop" and payload.get("reason") not in (None, "end_turn"): event = "closed"
earlier = [json.loads(l) for l in open(log)] if os.path.exists(log) else []
seen = sum(1 for e in earlier if e["event"] == event)
tool = payload.get("tool_name") or payload.get("toolName") or (payload.get("toolCall") or {}).get("name")
answer, used = None, None
if event == "pre" and tool != "ToolSearch":
    used = dialect
    answer = ({"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny",
                                      "permissionDecisionReason": DENY}} if used == "claude"
              else {"decision": "deny", "reason": DENY})
elif event == "stop" and seen == 0:
    used = dialect
    answer = {"decision": "block" if dialect == "claude" else "continue", "reason": BLOCK}
with open(log, "a") as f:
    f.write(json.dumps({"event": event, "tool": tool, "payload": payload, "answer": answer, "dialect": used,
                        "guided": os.environ.get("FD_GUIDED")}) + "\n")
if answer is not None: print(json.dumps(answer))
'''


def confined(root, agent):
    """The profile every agent runs under: reads as usual, writes only in `root`. codex alone keeps
    the keychain service, without which it checks no server certificate and reaches nothing; its
    login is a file here (`cli_auth_credentials_store`)."""
    keychain = "" if agent == "codex" else (
        '(deny mach-lookup (global-name "com.apple.SecurityServer") (global-name "com.apple.securityd"))')
    return (f'(version 1)(allow default)(deny file-write*)(allow file-write* (subpath "{root}") '
            '(literal "/dev/null") (literal "/dev/tty") (literal "/dev/ptmx") (regex #"^/dev/ttys") (regex #"^/dev/fd/"))' + keychain)


def environment(root, **extra):
    """Built up, not scrubbed down: a tab's `FLIGHT_DECK_*` variables would point a hook the agent
    loads at the running app, and a claude child-session marker turns its transcript off."""
    home = os.path.join(root, "home")
    e = {k: os.environ[k] for k in ("PATH", "USER", "LOGNAME", "LANG") if k in os.environ}
    e.update(HOME=home, TMPDIR=os.path.join(root, "tmp"), SHELL="/bin/zsh", TERM="xterm-256color",
             FD_GUIDED="1", DISABLE_AUTOUPDATER="1")
    e.update(extra)
    return e


def write(path, content):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as f:
        f.write(content if isinstance(content, str) else json.dumps(content))


def without_refresh(value):
    """A copy of a login with every refresh token blanked."""
    if isinstance(value, dict):
        return {k: "" if k in ("refresh_token", "refreshToken") else without_refresh(v) for k, v in value.items()}
    return value


def real(path):
    with open(os.path.expanduser(path)) as f:
        return json.load(f)


class Probe:
    def __init__(self, agent, root):
        self.agent, self.root = agent, os.path.realpath(root)
        self.project = os.path.join(self.root, "project")
        self.home = os.path.join(self.root, "home")
        self.log = os.path.join(self.root, "hooks.jsonl")
        for d in (self.project, self.home, os.path.join(self.root, "tmp")):
            os.makedirs(d, exist_ok=True)
        subprocess.run(["git", "init", "-q", self.project], check=True)
        self.hook = os.path.join(self.root, "hook.py")
        write(self.hook, HOOK.replace("DENY", repr(DENY)).replace("BLOCK", repr(BLOCK)))
        self.notes = {}
        self.deadline = time.time() + BUDGET

    def left(self, limit):
        """`limit` seconds, or what is left of the budget when that is less."""
        return max(0, min(limit, self.deadline - time.time()))

    def command(self, event):
        dialect = "agy" if self.agent == "gemini" else "claude"
        return f"'{sys.executable}' '{self.hook}' {event} {dialect} '{self.log}'"

    def claude_hooks(self, *events):
        names = {"start": "SessionStart", "pre": "PreToolUse", "stop": "Stop"}
        return {names[e]: [{"hooks": [{"type": "command", "command": self.command(e), "timeout": 30}]}]
                for e in events}

    def events(self):
        if not os.path.exists(self.log):
            return []
        with open(self.log) as f:
            return [json.loads(line) for line in f if line.strip()]

    def stops(self):
        return [e for e in self.events() if e["event"] == "stop"]

    def spawn(self, argv, env, **kw):
        return subprocess.Popen(["/usr/bin/sandbox-exec", "-p", confined(self.root, self.agent), *argv],
                                cwd=self.project, env=env, start_new_session=True, **kw)

    def kill(self, proc):
        for sig in (signal.SIGTERM, signal.SIGKILL):
            try:
                os.killpg(proc.pid, sig)
            except (ProcessLookupError, PermissionError):
                break
            time.sleep(1)
        # A daemon the agent detached is in a group of its own, but its working files are in the scratch folder.
        out = subprocess.run(["ps", "-axww", "-E", "-o", "pid=,command="], capture_output=True, text=True).stdout
        for line in out.splitlines():
            parts = line.split()
            if f"HOME={self.home}" in parts[2:] and int(parts[0]) != os.getpid():
                try:
                    os.kill(int(parts[0]), signal.SIGKILL)
                except ProcessLookupError:
                    pass

    # --- one launcher per agent -----------------------------------------------------------------

    def run(self, dry):
        getattr(self, "run_" + self.agent)(dry)

    def run_claude(self, dry):
        config = os.environ.get("CLAUDE_CONFIG_DIR")
        service = "Claude Code-credentials"
        if config:
            import hashlib
            service += "-" + hashlib.sha256(config.encode()).hexdigest()[:8]
        out = subprocess.run(["security", "find-generic-password", "-s", service, "-a", os.environ["USER"], "-w"],
                             capture_output=True, text=True, timeout=10)
        token = json.loads(out.stdout)["claudeAiOauth"]["accessToken"]
        env = environment(self.root, CLAUDE_CONFIG_DIR=os.path.join(self.home, ".claude"), CLAUDE_CODE_OAUTH_TOKEN=token)
        write(os.path.join(self.home, ".claude/.claude.json"), {
            "hasCompletedOnboarding": True, "theme": "dark", "projects": {self.project: {"hasTrustDialogAccepted": True}}})
        # Its own screen, not `-p`, where claude disables AskUserQuestion.
        self.run_tui(["claude", "--model", MODELS["claude"],
                      "--settings", json.dumps({"hooks": self.claude_hooks("start", "pre", "stop")})]
                     + ([] if dry else [PROMPT]), env, dry)

    def run_codex(self, dry):
        home = os.path.join(self.home, ".codex")
        write(os.path.join(home, "auth.json"), without_refresh(real("~/.codex/auth.json")))
        # Off by default outside plan mode; on here so that the question tool exists to be refused.
        write(os.path.join(home, "config.toml"), "cli_auth_credentials_store = \"file\"\n[features]\ndefault_mode_request_user_input = true\n")
        proc = self.spawn(["codex", "app-server"], environment(self.root, CODEX_HOME=home),
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=open(os.path.join(self.root, "stderr.log"), "w"))
        try:
            rpc = AppServer(proc, self)
            rpc.request("initialize", {"clientInfo": {"name": "adapterprobe", "version": "1"},
                                       "capabilities": {"experimentalApi": True}})
            rpc.send({"method": "initialized"})
            # The same two steps the app takes: hooks in the thread's own config, then trust by key.
            thread = rpc.request("thread/start", {
                "cwd": self.project, "model": MODELS["codex"], "approvalPolicy": "never", "sandbox": "danger-full-access",
                "config": {"model_reasoning_effort": "low", "hooks": self.claude_hooks("pre", "stop")}})["thread"]["id"]
            listing = rpc.request("hooks/list", {"threadId": thread})
            hooks = [h for entry in listing["data"] for h in entry["hooks"]]
            self.notes["hooksBeforeTrust"] = [{k: h.get(k) for k in ("key", "eventName", "source", "trustStatus", "matcher")} for h in hooks]
            rpc.request("config/batchWrite", {"reloadUserConfig": True, "edits": [
                {"keyPath": f'hooks.state."{h["key"]}".trusted_hash', "mergeStrategy": "upsert", "value": h["currentHash"]}
                for h in hooks]})
            listing = rpc.request("hooks/list", {"threadId": thread})
            self.notes["trustAfter"] = [h["trustStatus"] for entry in listing["data"] for h in entry["hooks"]]
            if dry:
                return
            rpc.request("turn/start", {"threadId": thread, "input": [{"type": "text", "text": PROMPT}]})
            rpc.until("turn/completed", 180)
        finally:
            self.kill(proc)

    def run_grok(self, dry):
        home = os.path.join(self.home, ".grok")
        write(os.path.join(home, "auth.json"), without_refresh(real("~/.grok/auth.json")))
        write(os.path.join(home, "hooks/probe.json"), {"hooks": self.claude_hooks("start", "pre", "stop")})
        self.run_tui(["grok", "--trust", "--always-approve", "-m", MODELS["grok"], "--effort", "low"]
                     + ([] if dry else [PROMPT]), environment(self.root, GROK_HOME=home), dry)

    def run_gemini(self, dry):
        base = os.path.join(self.home, ".gemini")
        # Kept whole: agy's access token lasts an hour, and Google does not replace the refresh token.
        write(os.path.join(base, "antigravity-cli/antigravity-oauth-token"), real("~/.gemini/antigravity-cli/antigravity-oauth-token"))
        write(os.path.join(base, "antigravity-cli/settings.json"), {"trustedWorkspaces": [self.project]})
        write(os.path.join(base, "antigravity-cli/cache/onboarding.json"),
              {"consumerOnboardingComplete": True, "onboardingComplete": True})
        # agy asks Google whether the account may use it before anything else, and says so here for free.
        models = self.spawn(["agy", "models"], environment(self.root), stdin=subprocess.DEVNULL,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        try:
            refused = re.search("not eligible|verify your account|not signed in", models.communicate(timeout=self.left(60))[0], re.I)
        finally:
            self.kill(models)
        if refused:
            self.notes["accountRefused"] = refused.group(0)
            return
        plugin = os.path.join(base, "config/plugins/flightdeck-probe")
        write(os.path.join(plugin, "plugin.json"), {"name": "flightdeck-probe"})
        flat = lambda e: [{"type": "command", "command": self.command(e), "timeout": 30}]
        write(os.path.join(plugin, "hooks.json"), {"flightdeck": {
            "SessionStart": flat("start"), "PreToolUse": [{"matcher": "*", "hooks": flat("pre")}], "Stop": flat("stop")}})
        self.run_tui(["agy", "--dangerously-skip-permissions", "--model", MODELS["gemini"]]
                     + ([] if dry else ["-i", PROMPT]), environment(self.root), dry)

    def run_tui(self, argv, env, dry):
        """The agent's own screen, because a question tool exists only where there is someone to ask."""
        import fcntl
        import termios
        master, slave = pty.openpty()
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 50, 160, 0, 0))
        proc = self.spawn(argv, env, stdin=slave, stdout=slave, stderr=slave)
        os.close(slave)
        screen, started, last, pressed = b"", time.time(), time.time(), False
        count = 0
        try:
            limit = self.left(20 if dry else 200)
            while time.time() - started < limit and proc.poll() is None:
                if select.select([master], [], [], 0.5)[0]:
                    try:
                        chunk = os.read(master, 65536)
                    except OSError:
                        break
                    screen += chunk
                    # A TUI that asks the terminal where the cursor is waits for the answer.
                    if b"\x1b[6n" in chunk:
                        os.write(master, b"\x1b[1;1R")
                    if b"\x1b[c" in chunk:
                        os.write(master, b"\x1b[?62c")
                now = self.events()
                if len(now) != count:
                    count, last = len(now), time.time()
                if len(self.stops()) >= 2 and time.time() - last > 3:
                    break
                quiet = time.time() - last
                if not dry and quiet > 45 and not self.stops() and not pressed:
                    # Nothing has happened since the last hook: the question is on screen. Answer it,
                    # so that the end of the turn can still be seen, and record that it got there.
                    pressed = self.notes["questionReachedPerson"] = True
                    os.write(master, b"\r")
                    last = time.time()
                elif quiet > 60 and (self.stops() or pressed):
                    break
        finally:
            self.kill(proc)
            os.close(master)
            with open(os.path.join(self.root, "screen.raw"), "wb") as f:
                f.write(screen)
            text = re.sub(rb"\x1b(\[[0-9;?<>=]*[ -/]*[@-~]|\][^\x07\x1b]*(\x07|\x1b\\)|[@-Z\\-_()][0-9A-B]?)", b" ", screen)
            self.notes["screen"] = re.sub(r"\s+", " ", text.decode("utf8", "replace"))[-3000:]

    # --- what it showed -------------------------------------------------------------------------

    def report(self):
        events = self.events()
        pre, stops = [e for e in events if e["event"] == "pre"], self.stops()
        question = [e for e in pre if e["tool"] in QUESTION_TOOLS[self.agent]]
        shell = any(e["tool"] == SHELL_TOOLS[self.agent] for e in pre)
        last = stops[-1]["payload"] if len(stops) > 1 else {}
        flag = next((k for k in ("stop_hook_active", "stopHookActive", "continuationActive") if k in (stops[0]["payload"] if stops else {})), None)
        message = next((k for k in ("last_assistant_message", "lastAssistantMessage") if k in (stops[0]["payload"] if stops else {})), None)
        return {
            "agent": self.agent,
            "preToolUse": {"fired": bool(pre), "tools": [e["tool"] for e in pre], "dialects": [e["dialect"] for e in pre],
                           "shellSeen": shell,
                           "shellRefused": shell and not os.path.exists(os.path.join(self.project, SHELL_MARK)),
                           "questionSeen": bool(question),
                           "questionRefused": bool(question) and not self.notes.get("questionReachedPerson")},
            "stop": {"fired": bool(stops), "count": len(stops), "continued": len(stops) > 1,
                     "flagKey": flag, "flags": [e["payload"].get(flag) for e in stops] if flag else [],
                     "messageKey": message, "messages": [e["payload"].get(message) for e in stops] if message else [],
                     "lastKeys": sorted(last)},
            "environmentReachedHook": [e["guided"] for e in events],
            "notes": self.notes,
            "events": events,
        }


class AppServer:
    """Just enough JSON-RPC over stdio for one codex thread and one turn."""

    def __init__(self, proc, probe):
        self.proc, self.probe, self.notes, self.id, self.buffer = proc, probe, probe.notes, 0, b""

    def send(self, message):
        self.proc.stdin.write(json.dumps(message).encode() + b"\n")
        self.proc.stdin.flush()

    def messages(self, limit):
        deadline = time.time() + self.probe.left(limit)
        while time.time() < deadline:
            while b"\n" in self.buffer:
                line, self.buffer = self.buffer.split(b"\n", 1)
                if line.strip():
                    yield json.loads(line)
            if select.select([self.proc.stdout], [], [], 0.5)[0]:
                chunk = os.read(self.proc.stdout.fileno(), 65536)
                if not chunk:
                    raise RuntimeError("the app-server closed its output")
                self.buffer += chunk
        raise RuntimeError(f"nothing within {limit}s")

    def note(self, message):
        method = message.get("method")
        if method == "hook/completed":
            run = message["params"]["run"]
            self.notes.setdefault("hookRuns", []).append({k: run.get(k) for k in ("eventName", "status", "entries")})
        elif method and "id" in message:
            # The server asking the person something. A question here means the hook did not refuse it.
            if method == "item/tool/requestUserInput":
                self.notes["questionReachedPerson"] = True
            self.notes.setdefault("serverRequests", []).append(method)
            self.send({"id": message["id"], "error": {"code": -32601, "message": "not answered by the probe"}})
        elif method in ("turn/completed", "error"):
            self.notes[method] = json.dumps(message["params"])[-600:]

    def request(self, method, params):
        self.id += 1
        self.send({"id": self.id, "method": method, "params": params})
        for message in self.messages(45):
            if message.get("id") == self.id and "method" not in message:
                if "error" in message:
                    raise RuntimeError(f"{method}: {message['error']}")
                return message["result"]
            self.note(message)

    def until(self, method, limit):
        for message in self.messages(limit):
            self.note(message)
            if message.get("method") == method:
                return


def probe(agent, root=None, dry=False):
    """Runs `agent` once and reports. The scratch folder holds a copy of a login, so it is removed
    here unless the caller made it."""
    made = root or tempfile.mkdtemp(prefix="hookprobe-")
    try:
        p = Probe(agent, made)
        try:
            p.run(dry)
        except Exception as e:
            p.notes["failure"] = f"{type(e).__name__}: {e}"
        return p.report()
    finally:
        if root is None:
            shutil.rmtree(made, ignore_errors=True)


if __name__ == "__main__":
    names = [a for a in sys.argv[1:] if not a.startswith("-")]
    if len(names) != 1 or names[0] not in AGENTS:
        sys.exit(f"usage: hookprobe.py <{'|'.join(AGENTS)}> [--dry]")
    print(json.dumps(probe(names[0], dry="--dry" in sys.argv), indent=2))
