#!/usr/bin/env python3
"""Writes what a bug report may say: scripts/bug-report-vocabulary.py <output> [--force]

A report's free text (log lines, errors, reasons) passes a filter that keeps only what Flight Deck can
have written itself (`BugReportVocabulary`). This is that list, a line for each entry:

  t  a sentence of the app's, as its sources have it, with a mark for each value filled in
     (`t<TAB>could not save <U+0001>: <U+0001>`). In a report the sentence stays and each value is judged
     on its own. This is where nearly every ordinary word comes from.
  e  the same, for an error: the only thing kept of what an agent printed.
  w  a word that stays wherever it stands. Short and written by hand, below: the small words, what
     errors are made of, and the names of tools.
  c  the value of a field: the name or the raw value of an enum's case. One that is an ordinary word
     stays only after `=` or in a field that holds nothing else.
  i  a name from the sources that is no ordinary word (`SessionStore`, `rate_limit`).
  k  the name of a field in a log line (`vp=`), which stays before `=`.
  s  a word of the names of macOS's functions, for the frames of a crash.
  r  a file, a folder or a host of the app's, whole (`work/plan.md`).

Single words used to be the whole list. 3,250 of them were plain words of the language, so a client's
sentence came through nearly whole (second review, N4). A word is kept now for the sentence it is in.

Run by Xcode as a build phase of the FlightDeck target (project.yml), straight into the app bundle.
It is not checked in: every new sentence in the app would then need a second commit, and every merge
would conflict in it. `BugReportVocabularyTests` runs this again and fails if the bundle's copy
differs.

Comments are left out, as they name people and projects. So are regular expressions, and the files in
`NOT_READ`, whose literals are lists of words and not sentences.
"""
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
FOLDERS = ["Sources/FlightDeck", "Sources/FleetKit", "Sources/IntakeKit", "Sources/PeerKit", "Sources/ProviderKit",
           "Sources/ArchView", "Sources/FlightDeckCLI", "Sources/HostDaemon", "Sources/AgentVMHelper", "Packages/HostKit/Sources",
           "Packages/GuideKit/Sources", "Sources/FDGuide"]
# The endings of host names, and the halves of the agents' names: `AgentNames` is asked for the pairs.
NOT_READ = {"BugReportRules.swift", "AgentNames.swift"}
HOLE = "\x01"

SMALL = """a an the this that these those it its i is are was were be been being am do does did has have had can could cannot may must will would should not no none nor
and or but if then else than so as at by for from in into of off on onto out over per to too under until up upon via with within without while when where which who what why how
before after again already also any all both each every few more most other same some such only own yet still there here now never ever once twice""".split()

# What errors are made of, whoever reports one: macOS, git, the agents' programs, the tools the app runs.
ERRORS = """abort aborted absent accept accepted access active allowed ambiguous answer answered argument arguments attempt attempts available bad begin broken busy bytes
cancel cancelled canceled cause changed closed code command commands complete completed conflict connect connected connection corrupt crash crashed created deadline denied deny deleted dependency destroyed
detached directory disabled disconnected dropped duplicate empty enabled end ended error errors exceeded exceeding exception exhausted exist existing exists exit exited expected expired fail failed failing failure
fatal file files folder folders forbidden format found gone halted hang hung ignored illegal incomplete incorrect interrupted invalid kill killed launched length limit limited line lines lock locked lost
malformed maximum memory message minimum mismatch missing mode moved nil null number online offline open opened operation option output overflow overloaded parse path paused pending permission permitted pid port
process processes protocol quit quota raised rate read reading ready reason received refused rejected released removed request requests required reset response restarted result resumed retries retry retrying returned
revoked running saved second seconds sent server signal size skipped slow socket stale start started starting status stderr stdin stdout stop stopped stuck succeeded success supported suspended syntax system
temporarily terminated termination time timed timeout token tokens too transient truncated try type unable unauthorized unavailable undefined unexpected unexpectedly unhandled unknown unreachable unreadable
unrecognized unresolved unsafe unsupported updated usage usage user valid value version violation wait waited waiting warning writable write written wrong zero true false yes ok
millisecond milliseconds minute minutes hour hours day days kilobyte kilobytes megabyte megabytes writes action taken event duration limit version""".split()

TOOLS = """cat chmod chown curl ditto docker env find fish git grep kill launchctl launchd log lsof make mkdir node npm npx perl pgrep pkill python python3 rsync sed sleep ssh sudo swift swiftc
tail tailscale tar tmux tofu unzip xargs xcodebuild xcrun zip zsh bash sh brew cargo rustc abduco fdindex flightdeck claude codex gemini grok opencode agy anthropic openai google xai flight deck hostd
br bv gh cd cp id ip js kb kib mb mib gb gib md ms io ui url urls vm vms cli api http https tcp udp tls ssl dns ssh json jsonl uuid utf ascii ansi pty tty eof fd mcp sse cpu gpu ram ttl usd utc gmt
opus sonnet haiku fable mini pro flash lite nano max spark macos darwin linux arm64 x86 x86_64 amd64 aarch64 ios iphone ipad mac macbook
bash read edit write glob grep task webfetch websearch exitplanmode askuserquestion todowrite notebookedit
jan feb mar apr jun jul aug sep sept oct nov dec mon tue wed thu fri sat sun january february april june july august september october november december
monday tuesday wednesday thursday friday saturday sunday redacted removed characters word number path usr bin sbin lib libexec etc var tmp dev private library applications contents macos frameworks resources
volumes users home homebrew opt cellar support logs caches diagnosticreports
eperm enoent esrch eintr eio ebadf echild eagain enomem eacces eexist enotdir eisdir einval enfile emfile enospc epipe erange edeadlk etimedout econnrefused econnreset econnaborted ehostunreach
enetunreach enotconn eaddrinuse enotempty eloop enametoolong sigabrt sigsegv sigbus sigill sigtrap sigkill sigterm sighup sigint sigpipe sigquit sigstop sigcont sigchld exc_crash exc_breakpoint exc_bad_access
exc_bad_instruction exc_resource exc_guard nserror nsexception nscocoaerrordomain nsposixerrordomain nsurlerrordomain nsosstatuserrordomain""".split()

# Values of the agents' and macOS's own fields.
VALUES = """assistant user system summary attachment snapshot progress queue operation meta boundary turn hook result tool thinking custom agent title text image document reasoning function call output web search
event msg plan patch world state context input planner generic message part step finish content prompt completed complete failed done deferred success end_turn tool_use max_tokens stop_sequence refusal
low medium high xhigh minimal ultra none auto default info error debug fault notice main train process thread launch terminal exited running task bug feature epic chore question docs linux arm64 debug release
ips diag hang spin crash allowed warning rejected five_hour seven_day overloaded rate_limit server_error invalid_request authentication_failed billing_error unknown""".split()

# Errors of programs that are not the app, as they print them.
KNOWN_ERRORS = """API Error: {}
API Error: {} {}
API Error: {} Overloaded
API Error: Connection error
API Error: Request timed out
Overloaded
Internal server error
Request too large
Prompt is too long
Credit balance is too low
Claude usage limit reached
usage limit reached
You've hit your limit
You've hit your usage limit
hit your session limit
hit your weekly limit
rate limit exceeded
rate_limit_error
overloaded_error
authentication_error
Invalid API key
Please run /login
Not logged in
OAuth token has expired
Failed to authenticate
Your previous response was cut off because it exceeded the output token limit
exceeded the output token maximum
stream disconnected before completion
stream error
unexpected status {}
Too Many Requests
Service Unavailable
Bad Gateway
Gateway Timeout
Reading additional input from stdin
No conversation found with session ID
command not found
No such file or directory
Permission denied
Operation not permitted
Operation timed out
Operation canceled
Connection refused
Connection reset by peer
Connection timed out
Connection closed by remote host
Host key verification failed
Could not resolve host
Network is unreachable
No route to host
Broken pipe
Bad file descriptor
Too many open files
No space left on device
Read-only file system
Resource temporarily unavailable
Resource deadlock avoided
Cannot allocate memory
Device not configured
Address already in use
Not a directory
Is a directory
Directory not empty
File exists
File name too long
Argument list too long
Invalid argument
Inappropriate ioctl for device
Input/output error
Interrupted system call
Segmentation fault
Abort trap
Illegal instruction
Trace/BPT trap
Killed: 9
Terminated: 15
exited with code {}
exit status {}
exit code {}
terminated by signal {}
The operation couldn’t be completed
The operation could not be completed
The request timed out
The network connection was lost
The Internet connection appears to be offline
A server with the specified hostname could not be found
Could not connect to the server
An SSL error has occurred
You don’t have permission to save the file “{}” in the folder “{}”
The folder “{}” doesn’t exist
The file “{}” couldn’t be opened because
The file “{}” couldn’t be saved in the folder “{}”
The file couldn’t be opened because
you don’t have permission to view it
there is no such file
The data couldn’t be read because it isn’t in the correct format
The data couldn’t be read because it is missing
The file doesn’t exist
not a git repository (or any of the parent directories)
Unable to create {}: File exists
Another git process seems to be running in this repository
Could not read from remote repository
refusing to merge unrelated histories
Automatic merge failed; fix conflicts and then commit the result
your local changes would be overwritten
unexpected end of JSON input
Unexpected token {} in JSON at position {}
database is locked
database disk image is malformed
maximum call stack size exceeded
JavaScript heap out of memory
Cannot find module
Traceback (most recent call last)
a tool required the {} permission that headless mode cannot prompt for, so it was auto-denied
Unexpectedly found nil while unwrapping an Optional value
Index out of range
Fatal error: {}
Assertion failed
Not enough bits to represent the passed value
Arithmetic overflow
terminating due to uncaught exception
Termination Reason: {}
""".strip().split("\n")
# What macOS writes in its reports of a hang or of too much work.
KNOWN_LINES = """MB of file backed memory dirtied over {} seconds
KB per second average
exceeding limit of {} KB per second over {} seconds
disk writes
cpu usage
wakeups
Action taken: none
Heaviest stack for the target process
on thread {}
Time Since Boot
Total CPU Time
Dispatch Thread Soft Limit Reached
abort() called
Library not loaded
Reason: tried
Application Specific Information""".split("\n")

REGEX = re.compile(r"\(\?|\[\^|A-Z|a-z|A-F|a-f|0-9|\\[bdswBDSWpPzZ]|\)\?|\][+*]|\{\d+,")
OPEN = re.compile(r'//|/\*|#*"""|#*"')
LETTERS = re.compile(r"[A-Za-z][A-Za-z'’]*")
ERROR = re.compile(r"(?i)error|fail|could not|couldn|cannot|can't|can’t|did not|didn|denied|refus|timed out|too long|not found|no such|invalid|unexpected|expired|exceed|limit|exit|missing|unreadable|unavailable|lost|stopped|rejected")
RUN = re.compile(r"[A-Za-z0-9_]+(?:[./-][A-Za-z0-9_]+)+")
# Where a planning request gets the reason it failed. Each sentence there is an error, whatever its words.
FAILURE = re.compile(r"\bfail\(\s*id\s*,|\.failure\s*=|TurnFailure\(message:|func exportMessage|func describe\(_ error: RunnerStartError|var userMessage")
FIELD = re.compile(r"\b([A-Za-z][A-Za-z_]{0,30})=")
COMPOUND = re.compile(r"[a-z0-9][A-Z]|_|[A-Za-z]-[A-Za-z0-9]|[A-Z]{2}[a-z]|[a-z]\d")
DECLARED = re.compile(r"\b(?:struct|class|enum|actor|protocol|func)\s+([A-Za-z_]\w*)")
CASES = re.compile(r"(?:^|[{;])\s*(?:indirect\s+)?case\s+([a-z_`]\w*`?(?:\s*(?:\([^)]*\)|=\s*[^,\n]+))?(?:\s*,\s*[a-z_`]\w*`?(?:\s*(?:\([^)]*\)|=\s*[^,\n;}]+))?)*)\s*(?=$|[;}])", re.M)
RAW = re.compile(r'=\s*"([^"\\]{1,40})"')
ESCAPES = {"n": "\n", "r": "\n", "t": "\t", "0": "", '"': '"', "'": "'", "\\": "\\"}


def string(source, at, hashes, multiline, literals):
    """Reads the literal whose text starts at `at`, a hole for each value in it; returns where it ends."""
    quote = '"""' if multiline else '"'
    close = quote + "#" * hashes
    escape = "\\" + "#" * hashes
    stops = re.compile(re.escape(close) + "|" + re.escape(escape) + ("" if multiline else "|\n"))
    text = []
    while True:
        found = stops.search(source, at)
        if not found:
            text.append(source[at:])
            at = len(source)
            break
        text.append(source[at:found.start()])
        at = found.end()
        if found.group() != escape:
            break
        if source.startswith("(", at):
            text.append(HOLE)
            at = interpolation(source, at + 1, literals)
        elif source.startswith("u{", at):
            end = source.find("}", at)
            text.append(chr(int(source[at + 2:end], 16)))
            at = end + 1
        elif source.startswith("\n", at):
            at += 1  # the sentence goes on in the next line
            text.append("\x02")
        else:
            text.append(ESCAPES.get(source[at:at + 1], ""))
            at += 1
    body = "".join(text)
    if multiline:
        body = re.sub(r"\n[ \t]+", "\n", body)
    literals.append(re.sub(r"\x02[ \t]*", "", body))
    return at


def interpolation(source, at, literals):
    """Past the `)` that ends `\\(`, whose expression can hold literals of its own."""
    depth, marks = 1, re.compile(r'[()]|#*"""|#*"')
    while depth:
        found = marks.search(source, at)
        if not found:
            return len(source)
        mark, at = found.group(), found.end()
        if mark == "(":
            depth += 1
        elif mark == ")":
            depth -= 1
        else:
            at = string(source, at, mark.count("#"), mark.endswith('"""'), literals)
    return at


def scan(source):
    """(literals, code without comments, code without comments and literals) of a Swift file."""
    literals, code, bare, at = [], [], [], 0
    while True:
        found = OPEN.search(source, at)
        if not found:
            code.append(source[at:])
            bare.append(source[at:])
            return literals, "".join(code), "".join(bare)
        code.append(source[at:found.start()])
        bare.append(source[at:found.start()])
        mark, at = found.group(), found.end()
        if mark == "//":
            end = source.find("\n", at)
            at = len(source) if end < 0 else end
        elif mark == "/*":
            depth = 1
            while depth:
                opened, closed = source.find("/*", at), source.find("*/", at)
                if closed < 0:
                    at = len(source)
                    break
                if 0 <= opened < closed:
                    depth, at = depth + 1, opened + 2
                else:
                    depth, at = depth - 1, closed + 2
        else:
            start = found.start()
            at = string(source, at, mark.count("#"), mark.endswith('"""'), literals)
            code.append(source[start:at])
            bare.append('""')


def statement(code, found):
    """From a match of FAILURE to the end of its call, its function or its line with those that go on from it."""
    rest = code[found.start():]
    if found.group().startswith(("func", "var")):
        return rest[:rest.find("\n    }")]
    end = rest.find("\n")
    while "(" in found.group() and (rest[:end].count("(") > rest[:end].count(")")) or re.match(r"\n\s*[?:+]", rest[end:]):
        end = rest.find("\n", end + 1)
        if end < 0:
            return rest
    return rest[:end]


def files(folders_too=False):
    for folder in FOLDERS:
        for where, folders, names in os.walk(os.path.join(ROOT, folder)):
            folders[:] = sorted(f for f in folders if f != ".build")
            if folders_too:
                yield where  # whose time is how a deleted file shows
            for name in sorted(names):
                if name.endswith(".swift") and name not in NOT_READ:
                    yield os.path.join(where, name)


# What the functions of macOS are named with, for the frames of a crash.
SYSTEM = """abort_with_payload wrapper internal objc_msgSend mach_msg2_trap overwrite kevent psynch cvwait mutexwait semwait ulock_wait wqthread pthread kill start_wqthread dispatch client callout lane barrier
sync async queue block invoke CFRunLoop Run Observers DoBlocks DoSource autoreleasepool release retain dealloc malloc free calloc realloc memmove bzero swift runtime demangle witness metadata closure thunk
specialized outlined dyld halt prepare start StructuredError KernelArgs UnsafeHeader APIs char const unsigned long void bool int NSApplication NSWindow NSView NSEvent NSMenu NSThread NSException raise throw terminate
assertion failure libsystem libswift libobjc libdispatch libdyld kernel dylib AttributeGraph update commit layout sublayers constraints display cycle SwiftUI AppKit CoreFoundation Foundation Quartz Core Graphics Metal Text Image Window View Controller Event Loop"""


def vocabulary():
    small = set(SMALL)
    entries = {("w", word) for word in SMALL + ERRORS + TOOLS} | {("c", word) for word in VALUES}

    def template(text, kind=None):
        for line in text.split("\n"):
            # A path in a sentence is masked like any other before the sentence is looked for.
            line = re.sub(HOLE + r"[\s\x01]*" + HOLE, HOLE, re.sub(r"[^\s\x01]*[/~@][^\s\x01]*", HOLE, line.strip()))
            # A piece with two words, one of them more than `of the`: less would mark any sentence.
            pieces = [[LETTERS.findall(word) for word in piece.split()] for piece in line.split(HOLE)]
            pieces = [[words[0] for words in piece if words] for piece in pieces]
            if any(len(words) > 1 and any(len(w) > 2 and w.lower() not in small for w in words) for words in pieces) and len(line) <= 600:
                entries.add((kind or ("e" if ERROR.search(line) else "t"), line))

    entries.update(("k", name) for name in ["Domain", "Code", "UserInfo", "NSFilePath", "NSURL", "NSUnderlyingError", "NSLocalizedDescription", "NSDebugDescription"])
    entries.update(("s", word) for word in SYSTEM.split())
    for line in KNOWN_ERRORS:
        entries.add(("e", line.replace("{}", HOLE)))
    for line in KNOWN_LINES:
        entries.add(("t", line.replace("{}", HOLE)))
    for path in files():
        with open(path, encoding="utf-8") as file:
            literals, code, bare = scan(file.read())
        if "/Intake/" in path or path.endswith("ChangeSetValidator.swift"):
            for found in FAILURE.finditer(code):
                for literal in scan(statement(code, found))[0]:
                    template(literal, "e")
        for literal in literals:
            if REGEX.search(literal) or len(literal) > 6000:
                continue
            template(literal)
            entries.update(("k", name) for name in FIELD.findall(literal))
            entries.update(("r", run.lower()) for run in RUN.findall(literal) if len(run) <= 80 and ("." in run or "/" in run))
            if re.fullmatch(r"[A-Za-z][\w.-]{1,47}", literal) and COMPOUND.search(literal):
                entries.add(("i", literal))
        for name in DECLARED.findall(bare):
            if COMPOUND.search(name) and len(name) <= 64:
                entries.add(("i", name))
        if os.path.basename(path) == "TaskKind.swift":
            # The kinds every project starts with. A project's own are its words.
            entries.update(("c", kind) for kind in re.findall(r'\bk\("([\w-]+)"', code))
        for cases in CASES.findall(code):
            for value in RAW.findall(cases):
                entries.add(("c", value))
            for name in re.findall(r"[A-Za-z_]\w*", re.sub(r'"[^"]*"|=[^,]*|\([^)]*\)', " ", cases)):
                entries.add(("i" if COMPOUND.search(name) else "c", name))
            for name in re.findall(r"(\w+)\s*:", re.sub(r'"[^"]*"', " ", cases)):
                entries.add(("k", name))
    return "".join(f"{kind}\t{text}\n" for kind, text in sorted(entries) if "\t" not in text)


def main():
    output = sys.argv[1]
    # Most builds change no source that this build phase has not seen.
    if "--force" not in sys.argv and os.path.exists(output):
        made = os.path.getmtime(output)
        if all(os.path.getmtime(path) < made for path in [os.path.abspath(__file__), *files(folders_too=True)]):
            return
    os.makedirs(os.path.dirname(os.path.abspath(output)), exist_ok=True)
    with open(output, "w", encoding="utf-8") as file:
        file.write(vocabulary())


if __name__ == "__main__":
    main()
