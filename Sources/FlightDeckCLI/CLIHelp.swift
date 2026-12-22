import Foundation

/// Every word `flightdeck --help` and `flightdeck help VERB` print: a one-paragraph overview,
/// the verbs grouped by what they act on, and one page per verb. Kept apart from the parser so
/// a page can be read (and tested) without parsing anything, and kept as data so the overview's
/// list and the pages can never name different verbs.
public enum CLIHelp {
    /// One verb's page. `name` is the topic as typed after `help` (`send`, `plan approve`).
    struct Page {
        let name: String
        /// One line: what the verb is for. Also the verb's row in the overview.
        let summary: String
        let usage: [String]
        /// What it does, in prose; re-flowed to 80 columns when printed.
        let about: String
        /// Operands and flags, `(term, meaning)`.
        var arguments: [(String, String)] = []
        var options: [(String, String)] = []
        var examples: [String] = []
    }

    /// A verb with subcommands (`plan`, `host`, …): its own page lists them.
    struct Family {
        let name: String
        let summary: String
        let about: String
    }

    struct Section {
        let title: String
        let blurb: String
        let pages: [Page]
    }

    // MARK: - Shared wording

    private static let sessionArg = ("S", "the session (tab): self, its exact title, its full id, or 4+ leading characters of its id")
    private static let projectArg = ("P", "the project: . or here (the project holding this directory), its path, its name, or 4+ leading characters of its id")
    private static let intakeArg = ("I", "the intake: its full id, 4+ leading characters of its id, or its exact title")
    private static let taskArg = ("TASK", "a task of the intake's review: its id as intake show I --review lists it, its exact title, or 4+ leading characters of its id")
    private static let lockPathArg = ("PATH", "a file: from this folder if it is there, or else from the top of the checkout. :/PATH is always from the top")
    private static let runArg = ("RUN", "a run id as printed by run, up or ps (r and digits, e.g. r7)")
    private static let serviceArg = ("SERVICE", "a service's run id, or the name of the recipe that started it")
    private static let runFlags: [(String, String)] = [
        ("--on H", "the host to run on; defaults to the recipe's host, then the project's default_host"),
        ("--include P", "also send the git-ignored file P (e.g. .env); repeatable. Ignored files are never sent otherwise"),
        ("--include-repo P[:DEST]", "also send the git repo containing P (relative to here), as a sibling of the host checkout, or at DEST relative to it (e.g. ../jsengine, or vendor/x). Its uncommitted work travels too; nothing it changes comes back. Repeatable; delegate.toml's include_repos adds more"),
        ("--fetch G", "copy files matching glob G back from the host when the run ends (e.g. build/**/*.xcresult); repeatable"),
        ("--env K=V", "set an environment variable on the host; repeatable. Your local environment is never sent"),
        ("--lane N", "run in checkout N (0-based) of this worktree on the host, alone, waiting while that lane is busy; for several concurrent runs that each need a build directory of their own. N must be below the host's maximum"),
        ("--pty", "run under a terminal sized to yours, for a command that needs one"),
        ("--screen", "the command needs the host's screen (UI tests); waits if another run holds it"),
        ("--detach", "print the run id and return at once; follow it with wait, logs or stop"),
    ]

    // MARK: - The catalogue

    static let sections: [Section] = [
        Section(
            title: "Sessions",
            blurb: "Watch, drive and manage the agent tabs Flight Deck has open.",
            pages: [
                Page(
                    name: "ls", summary: "list projects and their sessions",
                    usage: ["flightdeck ls [P | --project P]"],
                    about: """
                    Prints every project Flight Deck has open with its sessions: id, title, agent and
                    activity (idle, busy or waiting). A table on a terminal; JSON when piped or
                    with --json.
                    """,
                    arguments: [projectArg],
                    options: [("--project P", "same as giving P; show only that project")],
                    examples: ["flightdeck ls", "flightdeck ls . --json"]
                ),
                Page(
                    name: "tail", summary: "stream fleet events as they happen",
                    usage: ["flightdeck tail [--session S] [--since SEQ] [--no-snapshot]"],
                    about: """
                    Prints the current snapshot, then one JSON line per event until interrupted.
                    Survives a Flight Deck restart: it reconnects and resumes from the last event
                    it printed. A fresh {"type":"snapshot",…} line means the stream was reset.
                    A paired host whose host ls row changes (online, reclaiming, offline) prints a
                    {"t":"host.changed","host":{…}} line carrying the whole row.
                    """,
                    options: [
                        ("--session S", "only events for session S (\(sessionArg.1))"),
                        ("--since SEQ", "resume after event number SEQ instead of starting from now"),
                        ("--no-snapshot", "skip the opening snapshot; print events only"),
                    ],
                    examples: ["flightdeck tail --session self | jq .type"]
                ),
                Page(
                    name: "wait", summary: "block until a session reaches a state, or a delegated run ends",
                    usage: [
                        "flightdeck wait S --for idle|busy|waiting|gone [--timeout D]",
                        "flightdeck wait RUN [--timeout D] [--from N]",
                    ],
                    about: """
                    With --for, blocks until session S is idle (its turn ended), busy (working),
                    waiting (asking you something) or gone (closed), then exits 0. It waits as
                    long as it takes unless --timeout is given; on timeout it exits 1 with
                    timed_out. Use send --wait, not send then wait: the tab is still idle when
                    send returns.

                    With a run id (r7) and no --for, streams that delegated run's output until it
                    ends, then exits with the run's own exit status. It gives up after 9 minutes
                    by default with exit 124, which means the run is still going: wait again.
                    """,
                    arguments: [sessionArg, runArg],
                    options: [
                        ("--for STATE", "the session state to wait for: idle, busy, waiting or gone"),
                        ("--timeout D", "give up after D: seconds or 90s, 2m, 1h, 1m30s"),
                        ("--from N", "runs only: resume the output at byte offset N instead of replaying it all"),
                    ],
                    examples: ["flightdeck wait \"API refactor\" --for idle --timeout 600", "flightdeck wait r7"]
                ),
                Page(
                    name: "send", summary: "type a message into a session's agent",
                    usage: ["flightdeck send S TEXT [--wait [--timeout D]]"],
                    about: """
                    Types TEXT at session S's prompt and submits it, exactly as if you had typed
                    it. Returns once Flight Deck has accepted the text. With --wait, it then
                    blocks until the turn that text started has ended (idle, or waiting on you)
                    and prints the session.

                    Text that starts with - goes after --, or it is read as a flag.
                    Long or quote-heavy text: pass - as TEXT to read stdin, or --file PATH (exactly
                    one of TEXT, -, --file).
                    """,
                    arguments: [sessionArg, ("TEXT", "the message; quote it, or - for stdin")],
                    options: [
                        ("--wait", "block until the turn this message started has ended"),
                        ("--timeout D", "with --wait: give up after D: seconds or 90s, 2m, 1h, 1m30s (exit 1, timed_out)"),
                        ("--file PATH", "read TEXT from PATH instead (one trailing newline dropped); TEXT - reads stdin"),
                    ],
                    examples: [
                        "flightdeck send self \"run the tests\"",
                        "flightdeck send cafe1234 --wait --timeout 900 -- \"- fix the lint errors\"",
                    ]
                ),
                Page(
                    name: "peer", summary: "message another agent tab natively",
                    usage: [
                        "flightdeck peer ask TARGET TEXT [--timeout D] [--file PATH]",
                        "flightdeck peer send TARGET TEXT [--notify-when-idle] [--file PATH] [--from TAB]",
                        "flightdeck peer list|ls",
                        "flightdeck peer receive [--after CURSOR] [--from TAB]",
                        "flightdeck peer mcp",
                    ],
                    about: """
                    Native cross-agent messaging between agent tabs. ask sends a question and
                    blocks until the target answers, then prints the answer: one call, nothing
                    to poll. send delivers TEXT as a peer message and returns at once; a reply
                    wakes this tab by itself. TARGET is the tab's title, so no list is needed
                    first. TEXT may be - (read stdin) or replaced by --file PATH for long or
                    quote-heavy messages. list (or ls) shows the reachable tabs; receive reads this tab's relay inbox;
                    mcp serves the verbs over MCP. A send says "confirmed":true when the other
                    tab's inbox has the whole message, "confirmed":false when it was only written
                    (a Claude tab's inbox does not say), never that the model read it. Inside a
                    tab the sender is authenticated automatically. Exit 0 ok, 1 failed, 2 usage,
                    3 outcome unknown: nothing confirmed the send or ask in time, and it may
                    still be delivered. Look first with flightdeck timeline TARGET; running the
                    command again can deliver it twice, except where the error text says that
                    it does not.
                    """,
                    arguments: [("TARGET", "the tab's exact title, its id, a native conversation id, or a uds: address"),
                                ("TEXT", "the message; quote it, or - for stdin")],
                    options: [
                        ("--timeout D", "ask: how long to wait for the answer: seconds or 90s, 2m, 1h, 1m30s (default 110, at most 1h); exit 1 on no answer"),
                        ("--file PATH", "ask, send: read TEXT from PATH (one trailing newline dropped)"),
                        ("--notify-when-idle", "send: also report back when the target goes idle"),
                        ("--after CURSOR", "receive: only messages after this inbox cursor"),
                        ("--from TAB", "the sending tab, for a human shell outside any tab"),
                    ],
                    examples: ["flightdeck peer ask \"Standard Library\" \"Which gap-report sections does your spec cover?\"",
                               "flightdeck peer send \"The Plan\" \"U14 done; report in reports/u14.md\""]
                ),
                Page(
                    name: "new", summary: "open a new session in a project",
                    usage: ["flightdeck new P [--agent A [--account N] [--model M] [--effort E]]",
                            "              [--worktree NAME [--base REF]]"],
                    about: """
                    Opens a new tab in project P with its default agent, or with agent A. See
                    options P for the agents and accounts a project offers. An agent/account that
                    does not exist is refused (exit 2) with the list of ones that do.

                    With --worktree the tab runs in a new git worktree of P's repository, on a new
                    branch NAME, at P/.claude/worktrees/NAME; the printed row carries its path as
                    "worktree". It is refused (exit 2) when P is not a git repository, NAME is not
                    a valid new branch name or is taken, or the path exists. Merge the branch
                    yourself when the job is done; closing the tab leaves the worktree.
                    """,
                    arguments: [projectArg],
                    options: [
                        ("--agent A", "the agent to start (e.g. claude, codex); see flightdeck options P"),
                        ("--account N", "with --agent: that agent's Nth account, from 0 (the default)"),
                        ("--model M", "with --agent: start this tab on model M instead of the project's setting"),
                        ("--effort E", "with --agent: start this tab at reasoning effort E (e.g. low, high)"),
                        ("--worktree NAME", "run in a new worktree on a new branch NAME"),
                        ("--base REF", "with --worktree: start the branch at REF (default: P's HEAD)"),
                    ],
                    examples: ["flightdeck new .", "flightdeck new . --agent codex --account 1",
                               "flightdeck new . --agent grok --model grok-4.7-build-fast --effort low",
                               "flightdeck new . --worktree fix-login --base origin/main"]
                ),
                Page(
                    name: "options", summary: "list the agents and accounts new can open in a project",
                    usage: ["flightdeck options P"],
                    about: """
                    Prints the rows of project P's new-session menu: each agent and account that
                    flightdeck new P --agent A --account N can open.
                    """,
                    arguments: [projectArg]
                ),
                Page(
                    name: "close", summary: "close a session",
                    usage: ["flightdeck close S"],
                    about: """
                    Closes session S's tab, as its close button does. It can be reopened with
                    flightdeck reopen; flightdeck closed lists the ones that can.
                    """,
                    arguments: [sessionArg]
                ),
                Page(
                    name: "move", summary: "move a session's conversation to another project",
                    usage: ["flightdeck move S P"],
                    about: """
                    Moves session S's conversation into project P, in the same tab: the tab is
                    filed under P, the agent's transcript moves into P's transcript directory, and
                    the agent resumes running in P. Anything it was running stops first and picks
                    up again there. P need not be open in the sidebar yet: an existing directory
                    is opened as a project. Dragging a tab to another project in the sidebar only
                    refiles it; the agent keeps running where it was. Claude sessions only.
                    """,
                    arguments: [sessionArg, ("P", "the project: . or here, its path, its name, 4+ leading characters of its id, or the path of a directory to open as one")],
                    examples: ["flightdeck move self ~/Projects/other", "flightdeck move DuckDB quarry"]
                ),
                Page(
                    name: "reopen", summary: "reopen a closed session",
                    usage: ["flightdeck reopen ID"],
                    about: "Reopens a recently closed session. Find its id with flightdeck closed.",
                    arguments: [("ID", "the closed session's full id (a UUID); titles and prefixes are not accepted")]
                ),
                Page(
                    name: "closed", summary: "list recently closed sessions",
                    usage: ["flightdeck closed"],
                    about: "Lists recently closed sessions, newest first, with the ids flightdeck reopen takes."
                ),
                Page(
                    name: "rename", summary: "retitle a session",
                    usage: ["flightdeck rename S TITLE"],
                    about: "Sets session S's tab title. The new title then names it to every other verb.",
                    arguments: [sessionArg, ("TITLE", "the new title; quote it")],
                    examples: ["flightdeck rename self \"API refactor\""]
                ),
                Page(
                    name: "read", summary: "mark a session as read",
                    usage: ["flightdeck read S"],
                    about: "Clears session S's unread marker in the sidebar and on the phone.",
                    arguments: [sessionArg]
                ),
                Page(
                    name: "unread", summary: "mark a session as unread",
                    usage: ["flightdeck unread S"],
                    about: "Marks session S as unread, so it stands out in the sidebar until opened.",
                    arguments: [sessionArg]
                ),
                Page(
                    name: "collapse", summary: "collapse or expand a project in the sidebar",
                    usage: ["flightdeck collapse P [--off]"],
                    about: "Collapses project P's group in the sidebar, or expands it with --off.",
                    arguments: [projectArg],
                    options: [("--off", "expand the project instead")]
                ),
                Page(
                    name: "search", summary: "search past conversations",
                    usage: ["flightdeck search QUERY [--limit N]"],
                    about: """
                    Searches the transcripts of every agent's past conversations and prints the
                    matches, best first, along with the cloud (Claude Code Web) sessions the Mac has mirrored;
                    a cloud hit is marked with a cloud and shows its repository and branch.
                    Open one with flightdeck open. Plain lines on a terminal; JSON when piped or
                    with --json.
                    """,
                    arguments: [("QUERY", "the words to look for; quote a phrase")],
                    options: [("--limit N", "at most N matches (default 20)")],
                    examples: ["flightdeck search \"socket timeout\" --limit 5"]
                ),
                Page(
                    name: "open", summary: "open a past conversation in a new tab",
                    usage: ["flightdeck open CONVO [--project PATH]"],
                    about: "Resumes past conversation CONVO, as found by flightdeck search, in a new tab of the project at PATH. A cloud session (cse_...) is teleported into a checkout of its repository; --project names the checkout when the Mac cannot find one. A conversation that is already open selects its tab wherever it is filed, and says so when that is not PATH; flightdeck move moves it.",
                    arguments: [("CONVO", "the conversation id from flightdeck search")],
                    options: [("--project PATH", "the project directory to open it in; required for a local conversation, optional for a cloud session")]
                ),
                Page(
                    name: "timeline", summary: "print a page of a session's transcript",
                    usage: ["flightdeck timeline S [--before N | --after N | --around N] [--limit N]"],
                    about: """
                    Prints a page of session S's transcript: messages, tool calls and their
                    results. With no anchor it prints the latest page; the anchors page backwards
                    and forwards by entry index.
                    """,
                    arguments: [sessionArg],
                    options: [
                        ("--before N", "the entries just before entry N"),
                        ("--after N", "the entries just after entry N"),
                        ("--around N", "the entries centred on entry N"),
                        ("--limit N", "at most N entries (default 40)"),
                    ],
                    examples: ["flightdeck timeline self --limit 10"]
                ),
            ]
        ),
        Section(
            title: "Prompts and plans",
            blurb: "Answer what an agent is asking: permission dialogs, questions and plans waiting for review.",
            pages: [
                Page(
                    name: "prompt", summary: "show what a session is asking",
                    usage: ["flightdeck prompt S"],
                    about: """
                    Prints the permission dialog or question session S has open: its kind, call
                    id, questions and numbered options. Use it to build an answer.
                    """,
                    arguments: [sessionArg]
                ),
                Page(
                    name: "answer", summary: "answer a session's open dialog",
                    usage: ["flightdeck answer S allow|deny|SELECTIONS [--call C]"],
                    about: """
                    Answers the dialog flightdeck prompt S shows. A permission dialog takes allow
                    or deny. A question takes SELECTIONS: a JSON array holding, for each
                    question in order, the array of chosen option numbers (from 0). A sign-in
                    cannot be answered here; finish it on the Mac or phone.
                    """,
                    arguments: [
                        sessionArg,
                        ("allow | deny", "for a permission dialog"),
                        ("SELECTIONS", "for questions, e.g. '[[0,1],[2]]': options 0 and 1 of the first, option 2 of the second"),
                    ],
                    options: [("--call C", "the call id from flightdeck prompt; refuses the answer if a different dialog is now open")],
                    examples: ["flightdeck answer self allow", "flightdeck answer cafe1234 '[[1]]'"]
                ),
                Page(
                    name: "abort", summary: "press Escape at a stuck dialog",
                    usage: ["flightdeck abort S"],
                    about: """
                    Dismisses a dialog Flight Deck cannot identify, which leaves session S waiting
                    with nothing to answer. Only accepted for a session Flight Deck has judged to
                    be stuck that way; use answer for an ordinary dialog.
                    """,
                    arguments: [sessionArg]
                ),
                Page(
                    name: "interrupt", summary: "stop the turn a session is running",
                    usage: ["flightdeck interrupt S"],
                    about: """
                    Stops session S's running turn, as its agent's own stop key does (Escape, or
                    Ctrl+C for grok). Refused with not_busy when S is idle, because the key would
                    clear its draft, and with waiting when S is in a dialog: use answer or abort.
                    """,
                    arguments: [sessionArg],
                    examples: ["flightdeck interrupt cafe1234"]
                ),
                Page(
                    name: "tower", summary: "ask the control tower to act on your sessions, in plain words",
                    usage: ["flightdeck tower [--session S] -- WORDS", "flightdeck tower --yes"],
                    about: """
                    Hands WORDS to the control tower, the same one the phone's voice talks to. A
                    small model turns them into actions (send a prompt, answer a question, allow or
                    deny, approve a plan, stop a turn, show, open or close a session), Flight Deck
                    checks each one, carries it out, and prints the line the tower would say, then
                    each thing done. A close, a plan approval or an allow is held until you say
                    yes: it prints what waits, and flightdeck tower --yes confirms it within two
                    minutes. Session ids never go to the model; names, status and what each
                    session waits on do.

                    Exits 0, 3 when the tower's model could not be reached (nothing was done), or
                    1 when the tower is busy with another request or could not read its model's
                    answer. JSON when piped or with --json.
                    """,
                    arguments: [("WORDS", "what you want done, as you would say it")],
                    options: [("--session S", "the session the words are about when they name none; defaults to the one on the Mac's screen"),
                              ("--yes", "confirm what the last reply held back")],
                    examples: ["flightdeck tower -- tell Billing to run the full test suite", "flightdeck tower -- close Billing", "flightdeck tower --yes"]
                ),
                Page(
                    name: "plan approve", summary: "approve the plan a session is waiting on",
                    usage: ["flightdeck plan approve S [--feedback F]"],
                    about: "Approves the plan session S has open for review, so the agent goes ahead with it.",
                    arguments: [sessionArg],
                    options: [("--feedback F", "notes for the agent to take into account as it goes")]
                ),
                Page(
                    name: "plan reject", summary: "send a plan back for changes",
                    usage: ["flightdeck plan reject S [--feedback F]"],
                    about: "Rejects the plan session S has open for review and asks the agent to revise it.",
                    arguments: [sessionArg],
                    options: [("--feedback F", "what to change")]
                ),
                Page(
                    name: "plan annotate", summary: "comment on an open plan",
                    usage: ["flightdeck plan annotate S TEXT [--block N]"],
                    about: """
                    Adds a comment to the plan session S has open for review, without approving or
                    rejecting it. The comments go to the agent with the eventual verdict.
                    """,
                    arguments: [sessionArg, ("TEXT", "the comment; quote it")],
                    options: [("--block N", "attach it to the plan's Nth block (from 0) rather than to the whole plan")]
                ),
            ]
        ),
        Section(
            title: "Accounts",
            blurb: "Move a conversation to another account or account pool, e.g. when one runs out of usage.",
            pages: [
                Page(
                    name: "account list", summary: "list the accounts a session's agent can move to",
                    usage: ["flightdeck account list [--session S]", "flightdeck account ls [--session S]"],
                    about: "Lists the accounts and pools session S's agent can move to, and which one it is on now.",
                    options: [("--session S", "the session (default: self)")]
                ),
                Page(
                    name: "account switch", summary: "move a conversation to another account or pool",
                    usage: ["flightdeck account switch TARGET [--session S]"],
                    about: """
                    Moves session S's conversation onto TARGET and continues it there. Every word
                    after switch is the target, so a name with spaces needs no quotes.
                    """,
                    arguments: [("TARGET", "an account email, account name or pool name from account list")],
                    options: [("--session S", "the session (default: self)")],
                    examples: ["flightdeck account switch My Work"]
                ),
                Page(
                    name: "account pick", summary: "open Flight Deck's account picker for a session",
                    usage: ["flightdeck account pick [--session S]"],
                    about: """
                    Shows Flight Deck's own account picker over session S's tab, where one click moves
                    its conversation to another account or pool. Answers at once; the move, if the
                    user chooses one, happens in the app. What codex and grok tabs run for
                    /switch-account, since neither lets Flight Deck draw a menu in its screen.
                    """,
                    options: [("--session S", "the session (default: self)")]
                ),
            ]
        ),
        Section(
            title: "Delegated runs",
            blurb: """
            Run commands on another paired machine (a Mac mini, a Linux box, a cloud machine).
            Your uncommitted tree is synced there, output streams back, files the run changed
            come back as a patch, and the exit status is the remote command's own. A failure
            of delegation itself exits 125 with one flightdeck: line naming the next step.
            """,
            pages: [
                Page(
                    name: "run", summary: "sync this tree to a host and run a command there",
                    usage: [
                        "flightdeck run [--on H] [OPTIONS] -- CMD...",
                        "flightdeck run RECIPE [OPTIONS] [-- EXTRA_ARGS...]",
                    ],
                    about: """
                    Sends your working tree, uncommitted changes included, to a host, runs CMD (or
                    the recipe RECIPE from .flightdeck/delegate.toml) there, streams its output and
                    exits with its exit status. Files the command changed come back as a patch:
                    read it with flightdeck diff RUN, take it with flightdeck apply RUN. Ctrl-C is
                    forwarded to the host. A recipe marked long, or --detach, returns a run id at
                    once instead.
                    """,
                    arguments: [
                        ("RECIPE", "a recipe name; see flightdeck recipe ls"),
                        ("CMD...", "the command and its arguments, after --"),
                    ],
                    options: runFlags,
                    examples: [
                        "flightdeck run --on mini -- xcodebuild test -scheme App",
                        "flightdeck run ui-tests --fetch 'build/**/*.xcresult'",
                        "flightdeck run --on mini --include-repo ../jsengine -- mix test",
                    ]
                ),
                Page(
                    name: "exec", summary: "run a command in a host's checkout without syncing",
                    usage: ["flightdeck exec --on H [OPTIONS] -- CMD..."],
                    about: """
                    Runs CMD in the host's existing checkout of this project without sending
                    anything first. For looking around: ls, git status, xcrun simctl list.
                    """,
                    arguments: [("CMD...", "the command and its arguments, after --")],
                    options: runFlags.filter { !["--include P", "--include-repo P[:DEST]", "--fetch G"].contains($0.0) }
                ),
                Page(
                    name: "up", summary: "start a background service on a host",
                    usage: [
                        "flightdeck up RECIPE [OPTIONS]",
                        "flightdeck up --on H --port L:R... [OPTIONS] -- CMD...",
                    ],
                    about: """
                    Syncs this tree and starts a long-lived service (a database, a dev server) on
                    a host, forwarding its ports to 127.0.0.1 here. Prints the service's run id
                    and returns. It stops when this tab closes, or with flightdeck down.
                    """,
                    arguments: [
                        ("RECIPE", "a service recipe; see flightdeck recipe ls"),
                        ("CMD...", "the command and its arguments, after --"),
                    ],
                    options: [("--port L:R", "forward local port L to the host's port R; repeatable. Also 5432 (same both ends) and auto:5432 (any free local port)")]
                        + runFlags.filter { $0.0 != "--detach" },
                    examples: ["flightdeck up --on linux --port 5432 -- docker compose up db"]
                ),
                Page(
                    name: "down", summary: "stop a service",
                    usage: ["flightdeck down SERVICE"],
                    about: "Stops a service started with up, then runs its recipe's down command if it has one.",
                    arguments: [serviceArg]
                ),
                Page(
                    name: "restart", summary: "restart a service",
                    usage: ["flightdeck restart SERVICE"],
                    about: "Stops a service started with up and starts it again with the same command and ports.",
                    arguments: [serviceArg]
                ),
                Page(
                    name: "sync", summary: "push this tree into a running service's checkout",
                    usage: ["flightdeck sync SERVICE"],
                    about: """
                    Sends your current tree, and the --include-repo repos the service was started
                    with, to its checkout in place, without restarting it (unless its recipe sets
                    restart_on_sync).
                    """,
                    arguments: [serviceArg]
                ),
                Page(
                    name: "ps", summary: "list this session's runs and services",
                    usage: ["flightdeck ps"],
                    about: "Lists the delegated runs and services this session started: id, host, kind, state, command and forwarded ports."
                ),
                Page(
                    name: "logs", summary: "replay a run's output",
                    usage: ["flightdeck logs RUN [--follow] [--from N]"],
                    about: "Prints the output a run has written so far (up to 64 MiB; older output is dropped first).",
                    arguments: [runArg],
                    options: [
                        ("--follow, -f", "keep printing new output until the run ends"),
                        ("--from N", "start at byte offset N"),
                    ]
                ),
                Page(
                    name: "stop", summary: "cancel a run",
                    usage: ["flightdeck stop RUN"],
                    about: "Cancels a delegated run on its host.",
                    arguments: [runArg]
                ),
                Page(
                    name: "diff", summary: "show the files a run changed",
                    usage: ["flightdeck diff RUN"],
                    about: "Prints the patch of files RUN changed on the host. A patch over 1 MiB is written to a file and its path printed.",
                    arguments: [runArg]
                ),
                Page(
                    name: "apply", summary: "apply a run's changes to this tree",
                    usage: ["flightdeck apply RUN"],
                    about: """
                    Merges the patch of files RUN changed into your current tree. Where your tree
                    has moved on it leaves conflict markers rather than overwriting.
                    """,
                    arguments: [runArg]
                ),
            ]
        ),
        Section(
            title: "Recipes",
            blurb: "Named, reusable commands for delegated runs, kept in .flightdeck/delegate.toml (commit it).",
            pages: [
                Page(
                    name: "recipe ls", summary: "list this project's recipes and routes",
                    usage: ["flightdeck recipe ls"],
                    about: "Lists the recipes and routes in this project's .flightdeck/delegate.toml, with the default host and include list."
                ),
                Page(
                    name: "recipe check", summary: "validate .flightdeck/delegate.toml",
                    usage: ["flightdeck recipe check"],
                    about: "Checks this project's .flightdeck/delegate.toml and names each problem. Run it after editing the file by hand."
                ),
                Page(
                    name: "recipe add", summary: "save a command as a recipe",
                    usage: ["flightdeck recipe add NAME --run CMD [OPTIONS]"],
                    about: "Adds recipe NAME to this project's .flightdeck/delegate.toml, creating the file if needed.",
                    arguments: [("NAME", "the recipe's name, as run RECIPE and up RECIPE take it")],
                    options: [
                        ("--run CMD", "required: the command, as one quoted string"),
                        ("--host H", "the host it runs on when --on is not given"),
                        ("--service", "a long-lived service, started with up rather than run"),
                        ("--down CMD", "a service's shutdown command, run after it is stopped (e.g. docker compose down)"),
                        ("--restart-on-sync", "a service restarts after each flightdeck sync"),
                        ("--long", "run returns the run id at once, as with --detach"),
                        ("--screen", "needs the host's screen (UI tests)"),
                        ("--port L:R", "a port to forward; repeatable"),
                        ("--fetch G", "a glob of files to copy back; repeatable"),
                        ("--env K=V", "a variable set on the host; repeatable"),
                        ("--apply review|auto", "review (default): wait for flightdeck apply; auto: apply changes as soon as the run ends"),
                        ("--pool N", "how many checkouts of this worktree the host keeps (default: the host's maximum, 10), so that many runs can go at once"),
                    ],
                    examples: ["flightdeck recipe add ui-tests --run 'xcodebuild test -scheme AppUITests' --host mini --screen --long"]
                ),
            ]
        ),
        Section(
            title: "Hosts",
            blurb: "The machines paired with Flight Deck that delegated runs go to.",
            pages: [
                Page(
                    name: "host ls", summary: "list paired hosts",
                    usage: ["flightdeck host ls [--disk [HOST]]"],
                    about: "Lists the paired hosts and whether each is online. A cloud machine the cloud has given notice it is taking back (EC2 spot interruption, GCE preemption) shows as reclaiming, with the notice; --json carries it as interruption {action, time, source}.",
                    options: [("--disk [HOST]", "instead, show the disk each project's checkouts use, on HOST or on every host")]
                ),
                Page(
                    name: "host info", summary: "describe a host",
                    usage: ["flightdeck host info HOST"],
                    about: "Shows HOST's platform, Xcode and simulators, Docker, free disk and whether its screen is free.",
                    arguments: [("HOST", "a host name from flightdeck host ls")]
                ),
                Page(
                    name: "host prune", summary: "delete a host's checkouts",
                    usage: ["flightdeck host prune HOST [--repo R]"],
                    about: "Deletes the checkouts on HOST, and their build output with them, to free disk. The next run recreates what it needs.",
                    arguments: [("HOST", "a host name from flightdeck host ls")],
                    options: [("--repo R", "only this repository's checkouts")]
                ),
            ]
        ),
        Section(
            title: "Cloud machines",
            blurb: """
            Hosts Flight Deck creates in your own AWS or GCP account from an [infra.NAME] table
            in .flightdeck/delegate.toml. They cost money by the hour; each is destroyed at its
            ttl, or when idle. Failures exit 125, with one flightdeck: line per problem.
            """,
            pages: [
                Page(
                    name: "infra up", summary: "create a cloud machine",
                    usage: ["flightdeck infra up NAME"],
                    about: """
                    Creates the machine described by [infra.NAME] in this repo's
                    .flightdeck/delegate.toml and pairs it as a host. Takes minutes. Ctrl-C stops
                    watching, not the create: it carries on in Flight Deck. The machine belongs to
                    the session whose tab you run this in, so run it there; it is destroyed when
                    that session closes. If [infra.NAME] sets on_online, that command runs on this Mac
                    once the machine is ready, without holding this command up; the line
                    "on_online started (log: …)" says where its output goes.
                    """,
                    arguments: [("NAME", "the infra table's name")]
                ),
                Page(
                    name: "infra down", summary: "destroy a cloud machine",
                    usage: ["flightdeck infra down NAME", "flightdeck infra down --orphan KIND:ID"],
                    about: "Destroys machine NAME and everything created with it, or one leftover resource found by infra ls --orphans.",
                    arguments: [("NAME", "the machine's name")],
                    options: [("--orphan KIND:ID", "destroy this leftover resource instead")]
                ),
                Page(
                    name: "infra ls", summary: "list cloud machines and their cost",
                    usage: ["flightdeck infra ls [--orphans]"],
                    about: """
                    Lists the cloud machines with their state, hourly rate, spend so far and time left before ttl.
                    A machine whose [infra.NAME] sets on_online also shows that hook's ON_ONLINE state: running,
                    ok, failed (exit N), failed (signal N), failed (could not start) or interrupted. Its output
                    is in on-online.log in the machine's directory under infra/ in Flight Deck's state directory.
                    A machine whose [infra.NAME] sets seed also shows SEED: running, seeded COMMIT in Ns,
                    skipped (why), failed (why) or interrupted.
                    """,
                    options: [("--orphans", "instead, list resources left behind that no machine owns")]
                ),
                Page(
                    name: "infra doctor", summary: "check cloud tools and accounts",
                    usage: ["flightdeck infra doctor"],
                    about: "Checks the tools (OpenTofu, cloud CLIs) and the credentials cloud machines need, and names the fix for each problem."
                ),
                Page(
                    name: "infra extend", summary: "keep a cloud machine longer",
                    usage: ["flightdeck infra extend NAME DURATION"],
                    about: "Pushes machine NAME's ttl back by DURATION. It keeps costing money for that long.",
                    arguments: [("NAME", "the machine's name"), ("DURATION", "e.g. 30m, 1h or 1h30m")]
                ),
                Page(
                    name: "infra seed-key", summary: "the read-only deploy key a seed fetches with",
                    usage: ["flightdeck infra seed-key NAME [show]", "flightdeck infra seed-key NAME register [--yes]",
                            "flightdeck infra seed-key NAME rotate [--yes]", "flightdeck infra seed-key NAME remove [--yes]"],
                    about: """
                    [infra.NAME] seed = { remote = "origin", ref = "master" } makes a new cloud host fetch that
                    branch from GitHub before its first sync, so the sync sends only what the remote lacks.
                    The host fetches with a read-only deploy key Flight Deck keeps in its own state directory
                    (one per GitHub repo, 0600, no passphrase). register makes the key if there is none and
                    adds it to the repo with gh repo deploy-key add (never --allow-write); rotate replaces it
                    and deletes the old one on GitHub; remove deletes this Mac's copy and offers to delete the
                    GitHub one. Each GitHub step is printed first and asked at the terminal. Without a key, or
                    with seed removed, hosts sync their full history, as before.
                    """,
                    arguments: [("NAME", "the infra table's name")],
                    options: [("--yes", "run the GitHub steps without asking (each is still printed)")]
                ),
                Page(
                    name: "infra budget", summary: "this session's cloud budget",
                    usage: ["flightdeck infra budget [show]", "flightdeck infra budget [set] USD",
                            "flightdeck infra budget renew [USD]", "flightdeck infra budget clear"],
                    about: """
                    Shows or changes the cloud budget of the Flight Deck session this runs in (/budget
                    in Claude Code). It counts only the machines this session created. Once they have
                    spent it, they are destroyed and no new one starts. set keeps the spend so far;
                    renew starts again from zero now.
                    """,
                    arguments: [("USD", "dollars, e.g. 20 or $7.50")]
                ),
            ]
        ),
        Section(
            title: "Flight Control",
            blurb: """
            Drive Flight Control from a shell: the same steps the phone takes, over the same
            operations. Flight Control must be on for the project (Settings). Commands answer
            when Flight Deck has taken them, not when they are done: follow the result with
            intake wait. A refusal is one sentence on stderr and exit status 1.
            """,
            pages: [
                Page(
                    name: "intake ls", summary: "intakes per project, with the swarm",
                    usage: ["flightdeck intake ls [P]"],
                    about: """
                    Lists each project's intakes: id, state, whether it needs you, the round it is in,
                    its released tasks and its title, newest first. Each project's line says whether
                    Flight Control is on, whether intake create works there, and its swarm. A table on
                    a terminal; JSON when piped or with --json.
                    """,
                    arguments: [projectArg],
                    examples: ["flightdeck intake ls", "flightdeck intake ls . --json"]
                ),
                Page(
                    name: "intake show", summary: "an intake's detail, plan or review",
                    usage: ["flightdeck intake show I [--plan [--checkpoint N] [--changes] | --review]"],
                    about: """
                    Prints what the intake's screen shows: its state, what it is waiting for, the
                    board, agents, open questions, and which commands this Flight Deck takes. With
                    --plan, the plan's markdown at a checkpoint (the latest by default), its notes
                    and threads. With --review, the tasks under review (or released), what release
                    would write and whether it can; each task's OP and id are what the review verbs
                    take. --json prints the raw reply.
                    """,
                    arguments: [intakeArg],
                    options: [("--plan", "the plan's markdown"), ("--checkpoint N", "with --plan: that checkpoint"),
                              ("--changes", "with --plan: mark what changed from the previous checkpoint (JSON)"),
                              ("--review", "the review and release content")],
                    examples: ["flightdeck intake show 1a2b3c4d", "flightdeck intake show \"Fix login\" --review"]
                ),
                Page(
                    name: "intake create", summary: "start an intake from an intent",
                    usage: ["flightdeck intake create P [--allow-named-paths] -- \"what you want done\""],
                    about: """
                    Starts a Flight Control intake in project P and prints its id. Triage begins at
                    once, as with the Triage button. Refused with a sentence when Flight Control is
                    off for P or this Flight Deck cannot start one from here. When the intent names
                    files or folders outside the project, nothing is started: the refusal lists them. With
                    --allow-named-paths the command prints the list it was shown and runs again, granting
                    planning read-only access to exactly those. Credentials (~/.ssh, ~/.aws, …) are never granted.
                    """,
                    arguments: [projectArg, ("INTENT", "the outcome, as typed; the words after -- need no quotes")],
                    options: [("--allow-named-paths", "let planning read the outside paths the intent names, read-only")],
                    examples: ["flightdeck intake create . -- add dark mode to settings"]
                ),
                Page(
                    name: "intake wait", summary: "block until an intake reaches a state",
                    usage: ["flightdeck intake wait I --state STATE[,STATE] [--attention] [--timeout D]"],
                    about: """
                    Blocks until the intake is in one of the states, or needs you, then prints its
                    summary as JSON and exits 0. Follows Flight Deck's event stream and survives a
                    restart, as wait does. States: triaging, needsAnswers, awaitingChoice, parked,
                    shaping, review, releasing, released, partiallyReleased, failed, interrupted,
                    discarded (kebab-case works too). An intake that is already there returns at
                    once. Exit 124 on timeout, 1 when the intake disappears.
                    """,
                    arguments: [intakeArg],
                    options: [("--state S", "a state to wait for; repeatable or comma-separated"),
                              ("--attention", "also return when the intake needs you (questions, a choice, review, a failure)"),
                              ("--timeout D", "give up after D: seconds or 90s, 2m, 1h, 1m30s (exit 124)")],
                    examples: ["flightdeck intake wait \"Fix login\" --state review,failed --timeout 30m"]
                ),
                Page(
                    name: "intake release", summary: "release a reviewed plan as tasks",
                    usage: ["flightdeck intake release I"],
                    about: """
                    Releases the plan under review as tasks, after Flight Deck re-checks the whole
                    gate (undecided drift, nothing to write, an export that would refuse). Answers
                    when release has started; follow it with intake wait I --state released. A shut
                    gate says why.
                    """,
                    arguments: [intakeArg]
                ),
                Page(
                    name: "intake send-back", summary: "send tasks back to planning with a note",
                    usage: ["flightdeck intake send-back I [--note TEXT] [--chosen TASK]..."],
                    about: """
                    Sends the plan under review back to planning with a note saying what to change.
                    --chosen limits it to those tasks. A single task has no rounds to go back to.
                    """,
                    arguments: [intakeArg],
                    options: [("--note TEXT", "what to change; the Mac refuses an empty one"),
                              ("--chosen TASK", "a task to send back (see TASK); repeatable")]
                ),
                Page(
                    name: "intake drop", summary: "drop a task from the review",
                    usage: ["flightdeck intake drop I TASK"],
                    about: "Leaves the task out of the release. It takes the edges and follow-ups that hang off it, and intake restore brings it back.",
                    arguments: [intakeArg, taskArg]
                ),
                Page(
                    name: "intake restore", summary: "bring a dropped task back",
                    usage: ["flightdeck intake restore I TASK"],
                    about: "Undoes a drop. Naming a task that was taken with another's drop undoes that drop.",
                    arguments: [intakeArg, taskArg]
                ),
                Page(
                    name: "intake confirm", summary: "accept a task that drifted",
                    usage: ["flightdeck intake confirm I TASK"],
                    about: "Confirms a task the task graph has drifted under since triage, so release may include it.",
                    arguments: [intakeArg, taskArg]
                ),
                Page(
                    name: "intake reply", summary: "answer a blocked task's agent",
                    usage: ["flightdeck intake reply I TASK [--field FIELD=VALUE]... [--note TEXT]"],
                    about: """
                    Answers the question a released task's swarm agent stopped on (BLOCKED:). The
                    review lists the agent's form: intake show I --review. Flight Deck words the reply
                    and types it into the agent's tab. Refused when the block is over or changed.
                    """,
                    arguments: [intakeArg, taskArg],
                    options: [("--field F=V", "a form field by id (or label): a choice's option, a multi's options "
                               + "separated by commas, a check's yes or no, a text's words; repeatable"),
                              ("--note TEXT", "words to send besides the form (all of it when the agent asked in words only)")]
                ),
                Page(
                    name: "intake answer", summary: "answer the open clarifying questions",
                    usage: ["flightdeck intake answer I --answer QUESTION=VALUE... | --recommended"],
                    about: """
                    Answers the questions triage asked, as the phone's chooser does: one answer per
                    question, all at once. intake show I lists each question's id, kind and options.
                    A single takes an option id or label, or other:TEXT where it allows one; a multi
                    takes options separated by commas (or none); a toggle takes yes or no; a text
                    takes the words. Refused when the round moved on.
                    """,
                    arguments: [intakeArg],
                    options: [("--answer Q=V", "an answer; repeatable"),
                              ("--recommended", "for every question not given, the agent's recommended choice")]
                ),
                Page(
                    name: "intake choose", summary: "choose a fidelity for planning",
                    usage: ["flightdeck intake choose I FIDELITY"],
                    about: "Starts planning at the fidelity's stock rounds. Refused when no signed-in agent can run them.",
                    arguments: [intakeArg, ("FIDELITY", "single-task, sketch, feature-plan or full-plan")]
                ),
                Page(
                    name: "intake start", summary: "start a fidelity with its rounds edited",
                    usage: ["flightdeck intake start I FIDELITY [--config FILE]"],
                    about: """
                    Like choose, for a fidelity above single-task, but starting from the config in
                    FILE (the JSON of an intake's roundConfig, as intake show I --json prints it).
                    Without --config it starts the stock rounds. Refused when the stock rounds changed
                    since they were read.
                    """,
                    arguments: [intakeArg, ("FIDELITY", "sketch, feature-plan or full-plan")],
                    options: [("--config FILE", "the rounds to run, as JSON")]
                ),
                Page(
                    name: "intake rounds", summary: "edit a shaping intake's rounds",
                    usage: ["flightdeck intake rounds I --config FILE", "flightdeck intake rounds I [--refinement-cap N] [--polish-cap N] [--fresh-eyes on|off]"],
                    about: """
                    Saves an edit to the rounds the intake runs now. A stage that already ran stays
                    as it was and nothing changes while a round runs; the refusal says so. The flags
                    change those settings of the current config; --config replaces all of it.
                    """,
                    arguments: [intakeArg],
                    options: [("--config FILE", "the whole config, as JSON"), ("--refinement-cap N", "most refinement rounds"),
                              ("--polish-cap N", "most polish rounds"), ("--fresh-eyes on|off", "the fresh-eyes review and dedup")]
                ),
                Page(
                    name: "intake retry", summary: "re-run what halted planning, or finish a partial release",
                    usage: ["flightdeck intake retry I"],
                    about: """
                    Re-runs a failed round, or an intake that failed or was interrupted.
                    On a partiallyReleased intake, takes it back to review: the tasks the release
                    already made are kept and never made again. Fix what stopped it with
                    intake edit (tasks already made can't be edited there), then intake release.
                    """,
                    arguments: [intakeArg]
                ),
                Page(
                    name: "intake tape", summary: "press a planning transport key",
                    usage: ["flightdeck intake tape I COMMAND"],
                    about: """
                    Presses a key on the planning tape. Only the keys the tape allows now work;
                    intake show I lists them.
                    """,
                    arguments: [intakeArg, ("COMMAND", "step, next-major, to-review, pause, stop, extend or trim")]
                ),
                Page(
                    name: "intake default-play", summary: "set what Continue does",
                    usage: ["flightdeck intake default-play I MODE"],
                    about: "Sets how far a Continue click runs the tape.",
                    arguments: [intakeArg, ("MODE", "step, next-major or to-review")]
                ),
                Page(
                    name: "intake note", summary: "add, retype or remove a plan note",
                    usage: ["flightdeck intake note I TEXT [--kind K] [--checkpoint N [--block N [--quote Q]]]",
                            "flightdeck intake note I --retype NOTE --kind K", "flightdeck intake note I --remove NOTE"],
                    about: """
                    Adds a note the next round reads. With --checkpoint and --block it points at that
                    block of that checkpoint's plan (--quote narrows it to a phrase); without them it
                    is about the whole plan. A note a round has read can no longer change.
                    """,
                    arguments: [intakeArg],
                    options: [("--kind K", "comment (default), question, must-change, delete or replace"),
                              ("--retype NOTE", "give a pending note (its full id) another --kind"),
                              ("--remove NOTE", "withdraw a pending note (its full id)")]
                ),
                Page(
                    name: "intake thread", summary: "ask threads on the plan",
                    usage: ["flightdeck intake thread ls I", "flightdeck intake thread show I THREAD",
                            "flightdeck intake thread send I TEXT [--thread THREAD | --checkpoint N [--block N] [--quote Q]]",
                            "flightdeck intake thread answer I THREAD --answer QUESTION=VALUE... | --recommended",
                            "flightdeck intake thread resolve I THREAD", "flightdeck intake thread stop I THREAD"],
                    about: """
                    Conversations with an agent about the plan. send opens a new thread, and prints
                    its id, or replies to THREAD. answer answers the questions its newest turn asked
                    (as intake answer does). resolve closes it. stop cancels the answer being
                    written now; the thread stays open for a follow-up.
                    """,
                    arguments: [intakeArg, ("THREAD", "a thread: its full id, 4+ leading characters of its id, or its exact title")]
                ),
                Page(
                    name: "intake diff", summary: "accept or reject a thread's proposed edit",
                    usage: ["flightdeck intake diff accept I THREAD [DIFF]", "flightdeck intake diff reject I THREAD [DIFF]"],
                    about: """
                    Accepts or rejects an edit to the plan a thread proposed. DIFF may be left out
                    when the thread has just one waiting. Refused when a newer round left the diff
                    unable to apply.
                    """,
                    arguments: [intakeArg, ("THREAD", "as for intake thread"), ("DIFF", "a diff's full id or 4+ leading characters")]
                ),
                Page(
                    name: "swarm ls", summary: "a project's swarms, one per line",
                    usage: ["flightdeck swarm ls [P] [--json]"],
                    about: """
                    Lists every swarm, or one project's: the project, the intake it runs (ready tasks \
                    for a swarm with no intake), its state and summary, where its agents work, and the \
                    first 8 characters of its id. --json gives each swarm in full with its project's id. \
                    A Flight Deck too old to list swarms one by one shows none.
                    """,
                    arguments: [("P", "a project: its name, id, or a path inside it; default every project")],
                    examples: ["flightdeck swarm ls", "flightdeck swarm ls myapp --json"]
                ),
                Page(
                    name: "swarm why", summary: "why a task is not running",
                    usage: ["flightdeck swarm why P TASK [--json]"],
                    about: """
                    Says in one line why a task is not being worked on, or what is working on it: \
                    waiting on another task or a gate, its swarm paused or stopped, no agent for it yet, \
                    and so on. The answer is Flight Control's from its last check, at most 20 seconds \
                    old. --json adds the intake that owns the task and that intake's swarm.
                    """,
                    arguments: [projectArg, ("TASK", "the task's id, as intake tasks lists it")],
                    examples: ["flightdeck swarm why myapp fd-12"]
                ),
                Page(
                    name: "swarm pause", summary: "pause a project's swarms",
                    usage: ["flightdeck swarm pause P [--intake I]"],
                    about: "Pauses the project's swarms, or one intake's, as the Pause button does. Pausing a paused swarm does nothing.",
                    arguments: [projectArg],
                    options: [("--intake I", "pause only this intake's swarm (named as for intake show)")]
                ),
                Page(
                    name: "swarm resume", summary: "resume a project's swarms",
                    usage: ["flightdeck swarm resume P [--intake I]"],
                    about: "Lets the project's paused swarms, or one intake's, take tasks again.",
                    arguments: [projectArg],
                    options: [("--intake I", "resume only this intake's swarm (named as for intake show)")]
                ),
                Page(
                    name: "intake tasks", summary: "an intake's tasks, as the Tasks view shows them",
                    usage: ["flightdeck intake tasks I [--fresh] [--json]"],
                    about: """
                    Shows what the desktop's Tasks view shows for an intake in review or released: each task's
                    status, holder, whether its agent is blocked on a person, wave and ETA, the plan's ETA,
                    and any drift (a task the graph has since moved under). A table on a terminal; --json (or
                    piping) carries everything, including each task's dependencies and the estimate history.

                    A released intake's status is read from the task store only while something looks at it.
                    --fresh makes the Mac read it now and answer after that read (up to 5 seconds, then it
                    answers with the last status it kept and says so), so a script gets current status.
                    """,
                    arguments: [intakeArg],
                    options: [("--fresh", "read the live status now rather than answer from the last read")],
                    examples: ["flightdeck intake tasks 7B1C --fresh --json"]
                ),
                Page(
                    name: "swarm start", summary: "start a project's swarm",
                    usage: ["flightdeck swarm start P [--intake I] [--cap N|auto] [--pool-cap POOL=N]… [--token ID]"],
                    about: """
                    Starts the swarm the Run Tasks sheet starts: it routes the tasks, saves the routing it \
                    changed, and begins claiming them. Exits 0 once the swarm runs. Anything left out is what \
                    the sheet opens with; swarm options lists those. A project has one swarm: while it is \
                    running, paused or draining, this is refused until the swarm is stopped.
                    """,
                    arguments: [projectArg],
                    options: [("--intake I", "run only this released intake's tasks (id, 4+ leading characters or exact title); default every ready task"),
                              ("--cap N|auto", "agents at once, 1 to 16; auto (the default) is the biggest wave of the work, and rises if a later release widens the swarm"),
                              ("--pool-cap POOL=N", "agents at once from one pool, 1 to 16; repeat for more pools"),
                              ("--token ID", "makes a retry of this start safe; a fresh one is made by default")],
                    examples: ["flightdeck swarm start myapp --cap 4", "flightdeck swarm start myapp --intake 3F2A --pool-cap pool-1=2"]
                ),
                Page(
                    name: "swarm stop", summary: "stop a project's swarms",
                    usage: ["flightdeck swarm stop P [--intake I]"],
                    about: "Stops the project's swarms, or one intake's, as Stop Swarm does: their agents are retired. Stopping a stopped swarm does nothing.",
                    arguments: [projectArg],
                    options: [("--intake I", "stop only this intake's swarm (named as for intake show)")]
                ),
                Page(
                    name: "swarm options", summary: "what the Run Tasks sheet offers",
                    usage: ["flightdeck swarm options P [--intake I]"],
                    about: """
                    Lists the caps the sheet opens with and their range, the pools and agents it offers, the \
                    tasks it would list with the routing each would run under, and whether the project already \
                    has a swarm. Changes nothing.
                    """,
                    arguments: [projectArg],
                    options: [("--intake I", "the tasks of this released intake (named as for intake show); default every ready task")]
                ),
                Page(
                    name: "intake edit", summary: "change a task's fields in review",
                    usage: ["flightdeck intake edit I TASK --field NAME=VALUE [--field NAME=VALUE]…"],
                    about: """
                    Changes fields of one task in an intake that is in review. All the fields take or none \
                    do. An empty value clears an optional field. A task a plan creates takes every \
                    field; an existing task takes title, description, acceptance, priority and estimate.
                    """,
                    arguments: [intakeArg, ("TASK", "the task's id, or its exact title")],
                    options: [
                        ("--field NAME=VALUE", "title, description, acceptance, priority, labels (comma-separated), type or estimate (whole minutes)"),
                        ("--token UUID", "make a retry harmless: the same token is applied once"),
                    ],
                    examples: ["flightdeck intake edit 3f2a \"Add the cache\" --field estimate=45 --field priority=1"]
                ),
                Page(
                    name: "intake link", summary: "make a task depend on another in review",
                    usage: ["flightdeck intake link I TASK --needs OTHER"],
                    about: "Adds the dependency, refused if it would make the plan go round in a circle.",
                    arguments: [intakeArg, ("TASK", "the task that waits, by id or exact title"),
                                ("OTHER", "the task it waits for, by id or exact title")],
                    options: [("--token UUID", "make a retry harmless: the same token is applied once")]
                ),
                Page(
                    name: "intake unlink", summary: "remove a dependency in review",
                    usage: ["flightdeck intake unlink I TASK --needs OTHER"],
                    about: "Removes the dependency of TASK on OTHER from the plan.",
                    arguments: [intakeArg, ("TASK", "the task that waits, by id or exact title"),
                                ("OTHER", "the task it waits for, by id or exact title")],
                    options: [("--token UUID", "make a retry harmless: the same token is applied once")]
                ),
                Page(
                    name: "intake undo", summary: "undo the last review edit",
                    usage: ["flightdeck intake undo I"],
                    about: "Undoes the last review edit, whether it was made here or in the window, and nothing else: edits made since stay. Drops and restores count as edits. The window's undo and this one share one history.",
                    arguments: [intakeArg],
                    options: [("--token UUID", "make a retry harmless: the same token is applied once")]
                ),
                Page(
                    name: "intake redo", summary: "redo the review edit undone last",
                    usage: ["flightdeck intake redo I"],
                    about: "Puts back the review edit that was undone last, until another edit is made.",
                    arguments: [intakeArg],
                    options: [("--token UUID", "make a retry harmless: the same token is applied once")]
                ),
                Page(
                    name: "intake discard", summary: "throw an intake away",
                    usage: ["flightdeck intake discard I [--yes] [--token T]"],
                    about: """
                    Discards the intake, as the app's Discard does: it leaves the list and a running round is stopped. \
                    Nothing already written to tasks is undone. Destructive, so it asks first; pass --yes to skip the \
                    question (required without a terminal). Refused while the intake is releasing, and for a released \
                    intake: archive that instead.
                    """,
                    arguments: [intakeArg],
                    options: [("--yes", "do not ask"), ("--token T", "an idempotency key: the same T twice does it once")],
                    examples: ["flightdeck intake discard 3f2a9c1e-… --yes"]
                ),
                Page(
                    name: "intake archive", summary: "move an intake off the active list",
                    usage: ["flightdeck intake archive I [--yes] [--token T]"],
                    about: """
                    Archives the intake, as the app's Archive (and a released intake's Dismiss) does: it leaves the \
                    active list and stays on disk. While a round is running the app asks "Stop and archive?"; so does \
                    this, and --yes is the answer (required without a terminal, where it otherwise exits 2 and archives \
                    nothing). Refused while the intake is releasing. Already archived is not an error. Undo with intake \
                    unarchive; intake archived lists what can be.
                    """,
                    arguments: [intakeArg],
                    options: [("--yes", "stop a running round and archive, without asking"),
                              ("--token T", "an idempotency key: the same T twice does it once")]
                ),
                Page(
                    name: "intake archived", summary: "list a project's archived intakes",
                    usage: ["flightdeck intake archived P"],
                    about: "Lists the project's archived intakes, newest archive first, as JSON: id, title, state and archivedAt. Use an id with intake unarchive.",
                    arguments: [projectArg]
                ),
                Page(
                    name: "intake unarchive", summary: "bring an archived intake back",
                    usage: ["flightdeck intake unarchive ID [--token T]"],
                    about: "Returns an archived intake to the active list. A round its archive stopped stays stopped. Not archived is not an error.",
                    arguments: [("ID", "the intake's full id")],
                    options: [("--token T", "an idempotency key: the same T twice does it once")]
                ),
                Page(
                    name: "lock list", summary: "list the files agents are editing",
                    usage: ["flightdeck lock list [P] [--json]"],
                    about: """
                    Lists the file locks: each file, the agent and the task that hold it, and since when. \
                    Without P, a tab lists its own project's and a shell lists every project's. A table on a \
                    terminal; JSON when piped or with --json.
                    """,
                    arguments: [projectArg],
                    examples: ["flightdeck lock list ."]
                ),
                Page(
                    name: "lock why", summary: "say who is editing a file",
                    usage: ["flightdeck lock why PATH"],
                    about: "Says which agent is editing PATH, and for which task. Exits 1 when one is, and 0 when nobody is.",
                    arguments: [lockPathArg]
                ),
                Page(
                    name: "lock add", summary: "lock files by hand",
                    usage: ["flightdeck lock add [--shared] PATH..."],
                    about: """
                    Locks every PATH for this tab, or none of them when another agent holds one (exit 1). You \
                    do not need this to edit a file: editing it locks it, and committing it frees it. Use it \
                    for something wider, such as a folder or a service. A lock you add stays until you \
                    release it, your task is closed or your tab closes.
                    """,
                    arguments: [("PATH", "a file, a quoted pattern such as 'src/api/**', or a name of your own with a colon, such as stack:db. From this folder, or :/PATH from the top of the checkout")],
                    options: [("--shared", "other agents may take a shared lock too, but not edit")],
                    examples: ["flightdeck lock add 'db/migrations/**'", "flightdeck lock add stack:db"]
                ),
                Page(
                    name: "lock release", summary: "release your locks",
                    usage: ["flightdeck lock release PATH...", "flightdeck lock release --all"],
                    about: "Releases the locks you hold on each PATH, or all of yours in this project. Exits 1 when another agent holds one of them. A file's lock also goes when you commit the file.",
                    arguments: [lockPathArg],
                    options: [("--all", "every lock you hold in this project")]
                ),
                Page(
                    name: "lock wait", summary: "wait until a file is free, then lock it",
                    usage: ["flightdeck lock wait PATH [--timeout D]"],
                    about: """
                    Waits until no other agent is editing PATH, locks it for you and exits 0. A file just \
                    committed is free a few seconds later. Exits 1 when D runs out first: do other work, then \
                    wait again. Exits 3 at once when the other agent is waiting for a file that you hold: \
                    commit that file first.
                    """,
                    arguments: [lockPathArg],
                    options: [("--timeout D", "how long to wait: seconds or 90s, 2m, 1m30s; 90 seconds unless given, at most 540")],
                    examples: ["flightdeck lock wait src/Parser.swift --timeout 5m"]
                ),
                Page(
                    name: "lock cutover", summary: "show what Flight Deck will change in the git hooks",
                    usage: ["flightdeck lock cutover --dry-run [PATH...]"],
                    about: """
                    When it starts, Flight Deck moves each project's git hooks to its own, once. This shows what it \
                    will change, what will keep running and what it will leave alone, and changes nothing. It works \
                    while Flight Deck is closed.
                    """,
                    arguments: [("PATH", "a project's folder; without one, every project that Flight Control is on in")],
                    options: [("--dry-run", "required: only Flight Deck itself makes the change")]
                ),
                Page(
                    name: "landing status", summary: "show where each branch's landing stands",
                    usage: ["flightdeck landing status [P] [--json]"],
                    about: """
                    When an intake shares its project with another, it works on a branch of its own, and Flight Deck \
                    lands each finished wave on main. This asks Flight Deck, now, for every such branch: its intake, \
                    its branch, the wave and what the landing is doing, in Flight Deck's own words. A landing that \
                    has stopped and waits on you says so. A pipe gets JSON.
                    """,
                    arguments: [projectArg],
                    options: [("--json", "print the answer as JSON")],
                    examples: ["flightdeck landing status", "flightdeck landing status . --json"]
                ),
                Page(
                    name: "landing log", summary: "show the log of an intake's landing",
                    usage: ["flightdeck landing log I"],
                    about: "Prints the path of the file that holds the log of the intake's landing, then its last lines when Flight Deck has them.",
                    arguments: [intakeArg]
                ),
                Page(
                    name: "landing retry", summary: "land a stopped branch again",
                    usage: ["flightdeck landing retry I"],
                    about: "Tries again the landing of the intake's branch after it has stopped and waits on you. Exits 1, with the reason, when it has not stopped or cannot be tried again.",
                    arguments: [intakeArg]
                ),
                Page(
                    name: "landing integrator", summary: "the Integrator: resolved, blame, file, not-ours",
                    usage: ["flightdeck landing resolved [--about ID]",
                            "flightdeck landing blame TASK... [--about ID] --reason TEXT",
                            "flightdeck landing file [--about ID] --title TEXT [--body TEXT]",
                            "flightdeck landing not-ours [--about ID] --reason TEXT"],
                    about: """
                    For the Integrator, the agent that Flight Deck asks when a landing needs a hand: a merge with \
                    conflicts, or a test that fails after the merge. It answers the question it was asked with one \
                    of these. Flight Deck knows which landing it is from the tab, and refuses these from anyone \
                    else. Nothing here names an intake except for a person who answers in the Integrator's place. \
                    --about names the question, as Flight Deck gave it: an answer to an earlier one is refused, and \
                    only a person may leave it out.

                    resolved: every conflict is settled, and each such file is added with git add. Flight Deck \
                    commits the merge.

                    blame: the failure comes from these tasks, which go back to an agent with your reason.

                    file: the branch caused the failure, but no one task did; opens a new task on the branch.

                    not-ours: the branch caused none of the failures, and the logs show that all the other tests \
                    ran. Say for each failure why: main has it too, the machine failed in that one test, or the \
                    test is flaky. The branch goes to main as it is.

                    When none of these is true, or something that the branch did not cause stopped the tests \
                    early, the Integrator writes a line that starts with BLOCKED: instead, and a person decides.

                    A text of - alone is read from stdin, so a long reason or body can be piped in; any other \
                    text, one that starts with - or -- too, is taken as it is. --title is always one line of \
                    its own words and is never read from stdin.
                    """,
                    arguments: [("TASK", "a task id, as the task list shows it")],
                    options: [("--about ID", "the question this answers; a person may leave it out, for the one that is open"),
                              ("--reason TEXT", "why; - reads stdin"),
                              ("--title TEXT", "the new task's title"),
                              ("--body TEXT", "the new task's description; - reads stdin"),
                              ("--file PATH", "read the text of --body or --reason from a file instead"),
                              ("--intake I", "for a person: the intake whose landing this answers")],
                    examples: ["flightdeck landing blame fd-12 fd-14 --reason \"both edit the parser's token table\""]
                ),
                Page(
                    name: "project flight-control", summary: "turn Flight Control on or off for a project",
                    usage: ["flightdeck project flight-control P on", "flightdeck project flight-control P off [--yes]"],
                    about: """
                    Does what the project's menu does. on installs Flight Deck's commit guard and the task sync hook \
                    (and, for a project with no task workspace yet, initializes one, writing AGENTS.md), then marks the \
                    project enabled; it can take a while. off drains and stops the swarm, hands back its claims and \
                    file locks and stops watching; the repo is not edited, and it asks first (--yes answers; required \
                    without a terminal, where it otherwise exits 2 and changes nothing). Already in that state is \
                    not an error. Without Flight Control, intake creation is refused.
                    """,
                    arguments: [projectArg, ("on|off", "the state to put it in")],
                    options: [("--yes", "for off: do not ask")],
                    examples: ["flightdeck project flight-control . on"]
                ),
            ]
        ),
        Section(
            title: "Visual providers",
            blurb: "Providers draw the visuals in Flight Control planning. A provider is a folder with a provider.toml.",
            pages: [
                Page(
                    name: "provider check", summary: "validate a visual provider's folder",
                    usage: ["flightdeck provider check DIR [--run-samples] [--sample]"],
                    about: """
                    Reads DIR/provider.toml and reports every problem with its line number: the \
                    contract version, the kinds, and whether each kind's entry, instructions and \
                    assets exist inside the folder. A provider is valid whole or not at all.

                    A generator never runs unless you pass --run-samples. Then, for each kind \
                    that has input in DIR/samples/KIND/, it prints the exact command, runs it \
                    in the sandbox (no network, writes only to a private folder) on a private \
                    copy of the folder, and reports the result. Without the flag the last line \
                    says the generator was not run. This works on this Mac only, with Flight \
                    Deck closed.

                    --sample makes one sample visual per kind the way planning makes one: the \
                    kind's instructions go to claude's Haiku, which writes into a private draft \
                    folder and nowhere else, the generator runs in the sandbox, and the draft is \
                    checked exactly as planning checks it, with two retries. It spends tokens, so \
                    it runs only when you ask.

                    Exit status: 0 valid (warnings may print) · 1 problems found, or a sample \
                    failed · 2 usage error.
                    """,
                    arguments: [("DIR", "the provider's folder, the one holding provider.toml")],
                    options: [("--run-samples", "run the generator on samples/KIND/ in the sandbox"),
                              ("--sample", "make one sample visual per kind with a cheap model (spends tokens)")],
                    examples: ["flightdeck provider check .flightdeck/visual-providers/my-charts"]
                ),
            ]
        ),
        Section(
            title: "Canvas",
            blurb: "Persistent previews the app keeps and shows in a window.",
            pages: [
                Page(
                    name: "canvas", summary: "persistent app-owned previews (comps, checkpoints, export)",
                    usage: ["flightdeck canvas OPERATION [ID] [ARGUMENTS]"],
                    about: "Create, open, read, apply commands to, stream into and export a canvas. flightdeck canvas --help prints every operation.",
                    options: [("--help, -h", "every operation, with its arguments")]
                ),
            ]
        ),
        Section(
            title: "Code index",
            blurb: """
            One machine-wide index of your code, kept by a background daemon that any session or
            script can ask. It runs without Flight Deck open and is not reached over its control socket.
            """,
            pages: [
                Page(
                    name: "index", summary: "query and manage the code index",
                    usage: ["flightdeck index COMMAND [ARGUMENTS]"],
                    about: """
                    Passes everything after index to fdindex, the index's own command, so its flags are \
                    used as they are (--json and --help here are fdindex's). It starts the daemon when \
                    a query finds none running. Results begin with a view: line naming the worktree and \
                    commit that answered, and every path in them is absolute.

                    Queries run against the repository holding the current directory; give a path \
                    (absolute or relative) to ask about another. When the daemon cannot be reached \
                    the answer is state: UNAVAILABLE on stderr and exit status 3.

                    The fdindex used is $FLIGHTDECK_FDINDEX, else the one next to flightdeck, else the \
                    first on PATH. Exit status 127 means there is none.
                    """,
                    arguments: [
                        ("find NAME", "where a symbol is defined"),
                        ("grep PREFIX", "symbols by name prefix (--regex for a pattern, --search-bodies for text)"),
                        ("read SYMBOL|FILE", "a symbol's source, or a file or slice of one, with line numbers"),
                        ("outline FILE", "a file's symbols"),
                        ("refs SYMBOL", "every use of a symbol"),
                        ("calls NAME", "callers and callees"),
                        ("deps FILE", "what a file imports and what imports it"),
                        ("impact FILE", "what a change to a file could break"),
                        ("map", "the repository's most important files"),
                        ("stats [FILE]", "size and shape of the repository, or of one file"),
                        ("status", "the daemon: pid, version, uptime, views, builds, memory, store size"),
                        ("start | stop | restart", "run, stop or restart the daemon"),
                        ("install | uninstall", "keep the daemon running at login (a launchd agent), or stop doing so"),
                        ("build PATH", "index a worktree now and wait for it"),
                        ("gc PATH", "garbage-collect and vacuum that repository's store"),
                    ],
                    options: [
                        ("--cwd DIR", "ask as if run from DIR"),
                        ("--json", "print the raw reply"),
                        ("--store DIR", "use another store (its own daemon and socket), for a scratch run"),
                    ],
                    examples: ["flightdeck index find traverseStep", "flightdeck index refs update --cwd ~/Projects/app", "flightdeck index status"]
                ),
            ]
        ),
        Section(
            title: "Bookmarks",
            blurb: "The documents agents made for the person, in the sidebar and on the phone. A document an agent writes and names in its reply is bookmarked by itself, shortly after; add is for one that was not.",
            pages: [
                Page(
                    name: "bookmark add", summary: "put a document on the Bookmarks list",
                    usage: ["flightdeck bookmark add PATH [--title T] [--session S] [--keep]"],
                    about: """
                    Bookmarks the file, keeps a copy of it, and prints the bookmark's id. The patterns in
                    Settings do not apply. Its project is the one open in Flight Deck that holds the
                    file, or else the file's repository.

                    A file already on the list is left as it is: its id is printed, with a note on
                    stderr. A report's HTML and Markdown, side by side under one name, share one bookmark.
                    """,
                    arguments: [("PATH", "the file. It must exist")],
                    options: [
                        ("--title T", "what to call it; defaults to the document's own title, then its file name"),
                        ("--session S", "the tab it came from, when it is not this one: \(sessionArg.1.replacingOccurrences(of: "the session (tab): ", with: ""))"),
                        ("--keep", "never let it fall off the list"),
                    ],
                    examples: ["flightdeck bookmark add docs/decisions/billing.md", "flightdeck bookmark add report.html --title \"Q3 audit\" --keep"]
                ),
                Page(
                    name: "bookmark list", summary: "list the bookmarked documents",
                    usage: ["flightdeck bookmark list"],
                    about: "Newest first, each with its id and files. JSON when piped or with --json."
                ),
                Page(
                    name: "bookmark remove", summary: "take a document off the list",
                    usage: ["flightdeck bookmark remove PATH|ID"],
                    about: "Removes the bookmark. The file stays. It is not bookmarked by itself again until it changes; bookmark add puts it back at once.",
                    arguments: [("PATH|ID", "one of its files, its full id, or 4+ leading characters of its id")],
                    examples: ["flightdeck bookmark remove docs/decisions/billing.md"]
                ),
            ]
        ),
        Section(
            title: "Reporting a problem",
            blurb: "When Flight Deck itself misbehaves. An agent can only open a draft: a person reads it, sees its files, and sends it or not, in the app.",
            pages: [
                Page(
                    name: "bug-report open", summary: "open a draft report about Flight Deck",
                    usage: [
                        "flightdeck bug-report open --kind bug|struggle --area A --title T",
                        "    --description-file PATH|- [--intake I] [--session S]",
                    ],
                    about: """
                    Shows a quiet notice in the app, which asks the person whether to send it, and prints
                    the draft's id at once. It never waits for the answer and never sends anything:
                    only the person can, by pressing Send. While a draft waits, another one about the same
                    area is the same report: it prints the same id, and from the same tab its text
                    replaces the first one's until the person has opened it. A refusal ends in its code: declined (the
                    person said no to this tab), already_reported (one about that area went out today),
                    too_many_waiting (three wait already), reports_off (drafts are off in Settings).

                    Leave code, secrets and private content out of the text.
                    """,
                    options: [
                        ("--kind K", "required: bug (Flight Deck went wrong) or struggle (the person is stuck in its planning or tasks)"),
                        ("--area A", "required: planning, tasks, tabs, phone, hosts, guided or other"),
                        ("--title T", "required: one line, at most 200 characters"),
                        ("--description-file PATH", "required: what was tried, what happened and what was expected, at most 5000 characters; - reads stdin"),
                        ("--intake I", "the intake it is about: \(intakeArg.1.replacingOccurrences(of: "the intake: ", with: ""))"),
                        ("--session S", "the tab it is about, when it is not this one: \(sessionArg.1.replacingOccurrences(of: "the session (tab): ", with: ""))"),
                    ],
                    examples: ["flightdeck bug-report open --kind bug --area tabs --title \"A closed tab came back\" --description-file - <<'EOF'\nI closed the tab and quit. After the relaunch it was open again.\nEOF"]
                ),
                Page(
                    name: "bug-report status", summary: "say whether a report was sent",
                    usage: ["flightdeck bug-report status ID"],
                    about: """
                    Prints drafted (the person has not answered), sent and the reference (sent
                    FD-K7M2XQ4R), or declined. A tab can ask about the drafts it opened. This is the only
                    place the reference appears for an agent: it is never typed into the tab.
                    """,
                    arguments: [("ID", "the id bug-report open printed")],
                    examples: ["flightdeck bug-report status 3F2504E0-4F89-41D3-9A0C-0305E82C3301"]
                ),
            ]
        ),
        Section(
            title: "Guided mode",
            blurb: "Projects where Flight Deck guides the agent from a direction brief the person confirms.",
            pages: [
                Page(
                    name: "guide confirm-brief", summary: "ask the person to confirm a project's brief",
                    usage: ["flightdeck guide confirm-brief --project P [--wait]"],
                    about: """
                    Shows a card in Flight Deck with the brief in P/.guide/direction.md and two
                    buttons: Confirm, and Keep editing, which changes nothing. For an agent with no
                    plan approval of its own; fd-guide brief request-confirm runs it. P must be open
                    in Flight Deck and guided.

                    Without --wait it returns once the card is asked for. With --wait it blocks until
                    the person answers. Stopping it is safe: the card stays up, Flight Deck tells the
                    tab that asked the answer, and running it again waits for the same card.

                    Exits 0 when they confirmed, 1 when they chose Keep editing, 2 when P is not a
                    guided project open in Flight Deck or its brief cannot be shown (over 32 KB, or
                    not text), 3 when there is no brief, and 69 when Flight Deck could not be reached
                    or the request ended without an answer.
                    """,
                    options: [
                        ("--project P", "required: the project's folder, or any folder inside it"),
                        ("--wait", "block until the person answers"),
                    ],
                    examples: ["flightdeck guide confirm-brief --project . --wait"]
                ),
                Page(
                    name: "guide stage", summary: "change the stage beside this tab's terminal",
                    usage: ["flightdeck guide stage CHANGE"],
                    about: """
                    The stage is the panel beside a guided tab that shows the plan and offers the
                    person the next things to say. fd-guide keys, fd-guide show and fd-guide building
                    run this with CHANGE, a piece of JSON; run those instead. It only ever changes
                    the stage of the tab it is run in.

                    Exits 0 when done, 2 when the change was refused, with the reason, and 69 when
                    the tab has no stage open or Flight Deck could not be reached.
                    """
                ),
            ]
        ),
        Section(
            title: "Plumbing",
            blurb: "For Flight Deck itself and for scripts that need an operation with no verb yet.",
            pages: [
                Page(
                    name: "intake run", summary: "run an intake's planning rounds (Flight Deck only)",
                    usage: ["flightdeck intake run ID --root DIR"],
                    about: "The detached runner Flight Deck launches for a Flight Control intake. Not for running by hand.",
                    arguments: [("ID", "the intake's full id")],
                    options: [("--root DIR", "required: the intake's directory")]
                ),
                Page(
                    name: "intake threads", summary: "run an intake's ask threads (Flight Deck only)",
                    usage: ["flightdeck intake threads ID --root DIR"],
                    about: "The detached runner Flight Deck launches for a Flight Control intake's ask threads. Not for running by hand.",
                    arguments: [("ID", "the intake's full id")],
                    options: [("--root DIR", "required: the intake's directory")]
                ),
                Page(
                    name: "raw", summary: "send one protocol frame and print the replies",
                    usage: ["flightdeck raw FRAME", "flightdeck raw --help"],
                    about: "Sends one client frame to Flight Deck and prints every reply to it. Covers any operation that has no verb yet. The operations and their fields are listed below.",
                    arguments: [("FRAME", "a ClientFrame, as JSON")]
                ),
            ]
        ),
    ]

    static let families: [Family] = [
        Family(name: "plan", summary: "review the plan a session is waiting on",
               about: "Approve, reject or comment on a plan an agent has opened for review."),
        Family(name: "account", summary: "move a conversation to another account",
               about: "List the accounts a session's agent can use, and move its conversation to one."),
        Family(name: "recipe", summary: "manage this project's delegation recipes",
               about: "Recipes are named commands for run and up, kept in .flightdeck/delegate.toml."),
        Family(name: "host", summary: "inspect paired hosts",
               about: "The machines paired with Flight Deck that delegated runs go to."),
        Family(name: "infra", summary: "create and destroy cloud machines",
               about: "Cloud hosts created in your own AWS or GCP account. They cost money by the hour."),
        Family(name: "provider", summary: "check a visual provider",
               about: "Visual providers draw the visuals Flight Control planning shows. Check one before you use it."),
        Family(name: "intake", summary: "drive Flight Control intakes",
               about: "Start, follow, steer, edit, release and archive Flight Control intakes. intake run and intake threads are plumbing (see Plumbing)."),
        Family(name: "swarm", summary: "list, start, stop, pause and resume a project's swarms, and say why a task is not running",
               about: "A project's swarm works the tasks a released intake wrote. Start runs them with agents, as the Run Tasks sheet does."),
        Family(name: "lock", summary: "see and manage file locks",
               about: "Keeps agents of a swarm from editing one file at the same time. Editing a file locks it for the agent, and committing it frees it."),
        Family(name: "landing", summary: "see and retry how a branch reaches main",
               about: "An intake that shares its project with another works on a branch of its own, and Flight Deck lands each finished wave on main. status, log and retry are yours; resolved, blame, file and not-ours are the Integrator's (help landing integrator)."),
        Family(name: "bug-report", summary: "report a problem with Flight Deck",
               about: "Open a draft report for a person to send, and ask what became of it. No verb sends one."),
        Family(name: "bookmark", summary: "add, list and remove bookmarked documents",
               about: "The Bookmarks list: documents agents made for the person, on the Mac and the phone."),
        Family(name: "guide", summary: "confirm a guided project's direction brief, and change its stage",
               about: "A guided project is steered by a direction brief, .guide/direction.md, that the person confirms."),
        Family(name: "project", summary: "per-project settings",
               about: "Settings of a project open in Flight Deck: whether Flight Control is on."),
    ]

    static var pages: [Page] { sections.flatMap(\.pages) }

    // MARK: - Topics

    /// The help topic `words` name: the longest run of leading words that is a page or a family
    /// (`plan approve S` → `plan approve`, `plan` → `plan`). Nil when the first word names
    /// nothing, so the caller can refuse it as an unknown command.
    public static func topic(for words: [String]) -> String? {
        for count in stride(from: min(words.count, 2), through: 1, by: -1) {
            let candidate = words.prefix(count).joined(separator: " ")
            if candidate == "account ls" { return "account list" }
            if count == 2, words[0] == "landing", LandingArguments.integratorVerbs.contains(words[1]) { return LandingArguments.integratorTopic }
            if pages.contains(where: { $0.name == candidate }) || families.contains(where: { $0.name == candidate }) {
                return candidate
            }
        }
        return nil
    }

    /// The page for `topic`, or the overview when nil.
    public static func text(for topic: String?) -> String {
        guard let topic else { return overview }
        // `raw` also lists every op: its table is too wide to re-flow like a page's prose.
        if topic == "raw" { return render(pages.first { $0.name == "raw" }!) + "\n" + RawHelp.listing }
        if let page = pages.first(where: { $0.name == topic }) { return render(page) }
        if let family = families.first(where: { $0.name == topic }) { return render(family) }
        return overview
    }

    /// What a usage error prints under its message: the verb's usage lines when the command
    /// line names one, then where to read more.
    public static func hint(for args: [String]) -> [String] {
        let words = args.filter { !$0.hasPrefix("-") }
        guard let topic = topic(for: words) else {
            return ["Run flightdeck --help to see every command."]
        }
        let usage = pages.first(where: { $0.name == topic })?.usage
            ?? pages.filter { $0.name.hasPrefix(topic + " ") }.flatMap(\.usage)
        return ["usage:"] + usage.map { "  " + $0 } + ["Run flightdeck help \(topic) for details."]
    }

    // MARK: - Rendering

    static var overview: String {
        var lines = [
            "flightdeck — drive Flight Deck from the command line",
            "",
            wrap("""
            flightdeck talks to the running Flight Deck app over its local control socket. It \
            does what the app and the phone do: list and watch your agent sessions, type into \
            them, answer their questions and plans, open and close tabs, and search past \
            conversations. It also hands commands to other paired machines (delegated runs, \
            services, cloud machines). Inside a Flight Deck tab, self names that tab, so an \
            agent can use flightdeck on itself or orchestrate others.
            """, indent: ""),
            "",
            "Usage:",
            "  flightdeck COMMAND [ARGUMENTS] [--json] [--socket PATH]",
            "  flightdeck help COMMAND           (or flightdeck COMMAND --help)",
        ]
        for section in sections {
            let width = section.pages.map(\.name.count).max() ?? 0
            lines += ["", section.title + ":"]
            lines += wrap(section.blurb, indent: "  ").components(separatedBy: "\n")
            lines.append("")
            for page in section.pages {
                lines.append("    " + page.name.padding(toLength: width + 2, withPad: " ", startingAt: 0) + page.summary)
            }
        }
        lines += [
            "",
            "Naming things:",
            "  S, a session   self (this tab), its exact title, its full id, or 4+ leading",
            "                 characters of its id. An ambiguous name lists the candidates.",
            "  P, a project   . or here (the project holding this directory), its path, its",
            "                 name, or 4+ leading characters of its id.",
            "  I, an intake   its full id, 4+ leading characters of its id, or its exact",
            "                 title.",
            "",
            "Global options (anywhere before --):",
            "  --json         print JSON (also the default when output is not a terminal)",
            "  --socket PATH  the control socket; default $FLIGHT_DECK_CONTROL_SOCKET, then",
            "                 ~/Library/Application Support/Flight Deck/control.sock",
            "  --help, -h     help for the command it follows",
            "",
            "Flags go before or after operands. Text that starts with - goes after --:",
            "  flightdeck send S --wait -- \"- text\"",
            "",
            "Exit status:",
            "  0 ok · 1 refused by Flight Deck (the reason on stderr) · 2 usage error",
            "  69 Flight Deck is not reachable · 77 this agent's sandbox blocked the socket",
            "  Delegated runs: the remote command's own status; 124 wait timed out (still",
            "  running); 125 delegation itself failed. 124 is also intake wait timing out.",
        ]
        return lines.joined(separator: "\n")
    }

    static func render(_ page: Page) -> String {
        var lines = ["flightdeck \(page.name) — \(page.summary)", "", "Usage:"]
        lines += page.usage.map { "  " + $0 }
        lines += ["", wrap(page.about, indent: "")]
        lines += table("Arguments", page.arguments)
        lines += table("Options", page.options)
        if !page.examples.isEmpty {
            lines += ["", "Examples:"] + page.examples.map { "  " + $0 }
        }
        return lines.joined(separator: "\n")
    }

    static func render(_ family: Family) -> String {
        let subs = pages.filter { $0.name.hasPrefix(family.name + " ") }
        let width = subs.map(\.name.count).max() ?? 0
        // The head line wrapped too: a family's summary names every verb, and can outrun 80 columns.
        var lines = [wrap("flightdeck \(family.name) — \(family.summary)", indent: ""), "", wrap(family.about, indent: ""), "", "Commands:"]
        lines += subs.map { "  " + $0.name.padding(toLength: width + 2, withPad: " ", startingAt: 0) + $0.summary }
        lines += ["", "Run flightdeck help \(family.name) SUBCOMMAND for details."]
        return lines.joined(separator: "\n")
    }

    /// `Title:` and one row per entry, the meaning wrapped beside its term (or under it,
    /// when the term is too long to share the line).
    private static func table(_ title: String, _ rows: [(String, String)]) -> [String] {
        guard !rows.isEmpty else { return [] }
        let column = min((rows.map(\.0.count).max() ?? 0) + 4, 24)
        var lines = ["", title + ":"]
        for (term, meaning) in rows {
            let pad = String(repeating: " ", count: column)
            let body = wrap(meaning, indent: pad).components(separatedBy: "\n")
            let lead = "  " + term
            if lead.count < column {
                lines.append(lead.padding(toLength: column, withPad: " ", startingAt: 0) + body[0].dropFirst(column))
            } else {
                lines.append(lead)
                lines.append(body[0])
            }
            lines += body.dropFirst()
        }
        return lines
    }

    /// Re-flows `text` to 80 columns, each line led by `indent`. A blank line in `text` starts
    /// a new paragraph.
    static func wrap(_ text: String, indent: String, width: Int = 80) -> String {
        let paragraphs = text.components(separatedBy: "\n\n").map {
            $0.split(whereSeparator: \.isWhitespace).map(String.init)
        }
        return paragraphs.map { words in
            var lines: [String] = []
            var line = indent
            for word in words {
                if line.count > indent.count, line.count + 1 + word.count > width {
                    lines.append(line)
                    line = indent
                }
                line += (line.count > indent.count ? " " : "") + word
            }
            lines.append(line)
            return lines.joined(separator: "\n")
        }.joined(separator: "\n\n")
    }
}
