#!/usr/bin/env python3
"""Writes the words a bug report may hold: scripts/bug-report-vocabulary.py <output> [--force]

A report's free text (log lines, errors, reasons) passes a filter that keeps a word only if Flight
Deck could have written it itself (`BugReportVocabulary`). This file is that list: the words of the
string literals and log messages in Sources/, the names of its enum cases, types and functions, and
the short hand-written list below of words that tools and macOS write.

Run by Xcode as a build phase of the FlightDeck target (project.yml), straight into the app bundle.
It is not checked in: every new sentence in the app would then need a second commit, and every merge
would conflict in it. `BugReportVocabularyTests` runs this again and fails if the bundle's copy
differs.

Comments are left out, as they name people and projects. So are regular expressions, whose `[a-z]`
and `0-9` would let pieces of random text through, and words of one or two letters, for the same
reason, except the ones named here and the names of fields (`vp=`).
"""
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
FOLDERS = ["Sources/FlightDeck", "Sources/FleetKit", "Sources/IntakeKit", "Sources/PeerKit", "Sources/ProviderKit",
           "Sources/ArchView", "Sources/FlightDeckCLI", "Sources/HostDaemon", "Sources/AgentVMHelper", "Packages/HostKit/Sources",
           "Packages/GuideKit/Sources", "Sources/FDGuide"]

SHORT = """a i ad am an as at be br bv by cd cp db do eof fd gb gh go he hi id if in io ip is it js kb lf ls mb md me ms mv
my nl no of ok on or os pc ph pid pm pr ps pt py qr rc rg rm rs rx sh so ssh tb tls to ts tx ui up us utf uuid vm vs we""".split()

# What macOS, git, the agents' programs and the tools the app runs say, and no literal does.
WELL_KNOWN = """
abort aborted absent accept accepted access active actor address again allocate allocated allocation already application argument arguments
array assertion assist async attribute available bad base bash before begin binary bind blocked boot break broken buffer bug build builtin bundle bus busy
bytes cache call callback cancel cancelled cannot capacity catch cause certificate changed character child class client closed code command
common complete completed concurrent condition conflict connect connected connection context continue core corrupt corrupted count crash create credentials
current cycle data date deadline deadlock decode decoding default defer delete denied dependency description descriptor destination
destroyed device directory disabled disconnect disk display does domain done double down dropped dump duplicate during empty enabled encode
encoding end ended enough entry enum environment error errors event exceeded exception execute executable exhausted exist existing exists exit exited expected
expired explicitly extra fail failed failure false fatal fault field file filename files final find first folder for forbidden force foreground
fork format found frame framework from full function gateway generic get given group guard halted handle handler handshake hang
hash heap heartbeat host hostname hung idle ignored illegal index inside instance instead instruction internal interrupt interrupted invalid
items kernel key keychain kill killed kind known label lane large last launch layer layout length level library limit limited line lines link
list listen loaded local lock locked log long lookup loop lost main malformed many mapping matching maximum memory merge message method minimum
missing mode module mutation name network new next nil none not nothing null number object offline offset online only open opened operation
optional option options order origin other out output overflow overloaded owner page panic parameter parent parse parsing partial
password passphrase path pending permission permitted phase pipe platform please point pool port position process processes program protocol
python query queue quit quota raised range rate rather read readable reading ready reason received refused region register reject rejected release remote
remove removed rename repeated reply request require required reset resolve resource resources response restart result resume retry
return returned root row run runner running runtime same schema scheme script second seconds section segment segmentation select
semaphore send sent sequence server service session set shared shell short signal signature size skip sleep slow socket source
space stack stale start started state status step stop stopped storage stream string struct subscript subsystem success superseded
supported surface suspended swap symbol sync syntax system table tag target task temporarily temporary terminal terminate terminated
termination test text than that the then there this thread threads throttled throw time timeout timed token tokens too tool top total
transaction transfer transient trap tree true truncated try tty type unable unauthorized unavailable undefined unexpected unexpectedly
unhandled unique unit unknown unlock unreachable unreadable unrecognized unsafe unsupported until update updated upstream usage use
user using valid value values variable version view violation volume wait waiting wake warning was watch when while window with within without
word work worker workspace would wrapped writable write writing written wrong yes yet zero zombie zone
monday tuesday wednesday thursday friday saturday sunday january february march april may june july august september october november december
mon tue wed thu fri sat sun jan feb mar apr jun jul aug sep oct nov dec utc gmt
usr bin sbin lib libexec etc var tmp dev private system library applications contents macos frameworks resources volumes users home homebrew opt cellar
support logs caches diagnostic reports tcc launchd launchctl xpc
cat chmod chown curl ditto docker env find fish git grep head kill launchctl lsof make mkdir node npm npx open perl pgrep pkill printf python python3
rsync ruby sed sleep sort ssh sudo swift swiftc tail tailscale tar tee tmux tofu touch unzip xargs xcodebuild xcrun zip zsh brew cargo rustc abduco fdindex flightdeck
claude codex gemini grok opencode agy anthropic openai google xai deck flight
opus sonnet haiku fable codex mini max pro flash lite preview thinking nano spark latest fast turbo coder medium high low xhigh minimal ultra none auto
eperm enoent esrch eintr eio ebadf echild eagain enomem eacces eexist enotdir eisdir einval enfile emfile enospc epipe erange edeadlk etimedout econnrefused
econnreset econnaborted ehostunreach enetunreach enotconn eaddrinuse enotempty eloop enametoolong exc sigabrt sigsegv sigbus sigill sigtrap sigkill sigterm sighup
sigint sigpipe sigquit sigstop sigcont sigchld sigusr breakpoint corpse crashed watchdog jetsam
nserror nsexception nscocoaerrordomain nsposixerrordomain nsurlerrordomain nsosstatuserrordomain nsunderlyingerror nslocalizeddescription nsfilepath nsurl nsdebugdescription userinfo
cfrunloop runloop run observers observer dispatch libdispatch libsystem pthread workq kevent mach msg overwrite psynch cvwait mutexwait mutex semwait ulock wait objc release retain
autorelease autoreleasepool dealloc malloc free calloc realloc memmove platform bzero start wqthread thread nsapplication nswindow nsview nsevent nsrunloop nsmenu nsthread
appkit appkitcore foundation corefoundation swiftui swiftuicore attributegraph quartzcore coregraphics metal combine uikit libobjc libswiftcore libswiftconcurrency dyld dyld4 ghosttykit fleetkit intakekit
hiservices hitoolbox graph update commit layout sublayers constraints needed displaycycle pulse receive modal loop perform block invoke client callout barrier drain serial concurrent global timer source
swift concurrency task executor witness metadata closure partial apply thunk specialized outlined copy assign init deinit getter setter modify reabstraction
assistant user progress summary attachment snapshot history enqueue dequeue remove queue operation meta compact boundary turn duration hook result tool thinking stop local last prompt custom agent title mode
response item reasoning function call output web search event msg token count complete aborted plan delta exec patch apply begin end mcp world state turns compaction
chunk thought execution background tasks planner generic input asked resolved part step finish
overloaded invalid rate server billing authentication credits balance context window maximum
dirtied average exceeding epic chore feature
utilization hour five seven day weekly unified reset resets
darwin linux arm64 x86 amd64 aarch64 macbook mac macmini ios iphone ipad
""".split()

REGEX = re.compile(r"\(\?|\[\^|A-Z|a-z|A-F|a-f|0-9|\\[bdswBDSWpPzZ]|\)\?|\][+*]|\{\d+,")
OPEN = re.compile(r'//|/\*|#*"""|#*"')
WORD = re.compile(r"[A-Za-z][A-Za-z0-9]*")
# `work/plan.md`, `api.anthropic.com`: kept whole too, as the filter takes a file or a host only whole.
RUN = re.compile(r"[A-Za-z0-9_]+(?:[./-][A-Za-z0-9_]+)+")
PIECE = re.compile(r"[A-Z]+(?![a-z])|[A-Z]?[a-z]+")
# The name of a field in a log line can be short: `boxEmpty(vp=2614)`.
FIELD = re.compile(r"\b([A-Za-z]{2})=")
DECLARED = re.compile(r"\b(?:struct|class|enum|actor|protocol|func)\s+([A-Za-z_]\w*)")
CASES = re.compile(r"^\s*(?:indirect\s+)?case\s+([a-z_`]\w*`?(?:\s*(?:\([^)]*\)|=\s*[^,\n]+))?(?:\s*,\s*[a-z_`]\w*`?(?:\s*(?:\([^)]*\)|=\s*[^,\n]+))?)*)\s*$", re.M)


def string(source, at, hashes, multiline, literals):
    """Reads the literal whose text starts at `at`; returns where it ends."""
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
            text.append(" ")
            at = interpolation(source, at + 1, literals)
        else:
            text.append(" ")  # \n, \t, \" and the rest
            at += 1
    literals.append("".join(text))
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
    """(literals, code without comments and literals) of a Swift file."""
    literals, code, at = [], [], 0
    while True:
        found = OPEN.search(source, at)
        if not found:
            code.append(source[at:])
            return literals, "".join(code)
        code.append(source[at:found.start()])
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
            at = string(source, at, mark.count("#"), mark.endswith('"""'), literals)
            code.append('""')


def files(folders_too=False):
    for folder in FOLDERS:
        for where, folders, names in os.walk(os.path.join(ROOT, folder)):
            folders[:] = sorted(f for f in folders if f != ".build")
            if folders_too:
                yield where  # whose time is how a deleted file shows
            for name in sorted(names):
                if name.endswith(".swift"):
                    yield os.path.join(where, name)


def vocabulary():
    words = set(SHORT) | set(WELL_KNOWN)

    def add(text):
        words.update(name.lower() for name in FIELD.findall(text))
        words.update(run.lower() for run in RUN.findall(text) if len(run) <= 80 and ("." in run or "/" in run))
        for word in WORD.findall(text):
            # Longer than any word, these are keys, hashes and encoded data.
            if len(word) > 48:
                continue
            for piece in [word] + PIECE.findall(word):
                if len(piece) > 2:
                    words.add(piece.lower())

    for path in files():
        with open(path, encoding="utf-8") as file:
            literals, code = scan(file.read())
        for literal in literals:
            if not REGEX.search(literal):
                add(literal)
        for name in DECLARED.findall(code):
            add(name)
        for cases in CASES.findall(code):
            add(re.sub(r"=[^,]*", " ", cases))  # and what each carries: `boxEmpty(ageMs: 12)`
    return "\n".join(sorted(words)) + "\n"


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
