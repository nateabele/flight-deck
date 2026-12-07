import Foundation

/// The sh that Flight Deck puts in a repository. POSIX sh only: `/bin/sh` is bash on one Mac and
/// dash on another.
public enum HookScripts {
    /// Every hook git runs on the client, dispatched whether or not the folder has it, so that one
    /// added later runs too.
    public static let clientHooks = [
        "applypatch-msg", "pre-applypatch", "post-applypatch", "pre-commit", "pre-merge-commit", "prepare-commit-msg",
        "commit-msg", "post-commit", "pre-rebase", "post-checkout", "post-merge", "pre-push", "pre-auto-gc", "post-rewrite",
        "sendemail-validate",
    ]
    /// Dispatched only when the folder has them. git runs the first two on every ref or index write;
    /// the rest run on a push to this repository, and `push-to-checkout` and `proc-receive` change
    /// what git does just by being there.
    public static let rareHooks = [
        "reference-transaction", "post-index-change", "pre-receive", "update", "post-receive", "post-update",
        "push-to-checkout", "proc-receive",
    ]

    static let guardPath = "hooks.d/pre-commit/50-flight-deck-guard"
    private static let runnerMark = "# Flight Deck's hook runner."

    /// A runner of any version: it is replaced, never kept as the user's own hook.
    static func isRunner(_ data: Data) -> Bool {
        data.starts(with: Data("#!/bin/sh\n\(runnerMark)".utf8))
    }

    /// The same text for every hook; it takes the hook's name from its own.
    ///
    /// - `names` is listed in C order, in a subshell, so no script sees a changed locale.
    /// - Remove can take this runner out while it waits on a script. It puts the hook that was
    ///   `.orig` where this runner was, so a vanished `.orig` is found at `$0`. Skipping it instead
    ///   would let a commit through unchecked.
    public static let runner = Data("""
    #!/bin/sh
    \(runnerMark) It runs each script in hooks.d/<hook>, in name order,
    # then <hook>.orig, and stops at the first that fails.
    hook=${0##*/}
    case $0 in
    */*) dir=${0%/*} ;;
    *) dir=. ;;
    esac
    orig=$dir/$hook.orig

    can_run() { [ -f "$1" ] && [ -x "$1" ]; }

    input=
    case $hook in
    pre-push | post-rewrite)
      input=$(mktemp "${TMPDIR:-/tmp}/flight-deck-hook.XXXXXX" 2>/dev/null) ||
        input=$(mktemp /tmp/flight-deck-hook.XXXXXX) || exit 1
      trap 'rm -f "$input"' EXIT
      trap 'exit 129' HUP
      trap 'exit 130' INT
      trap 'exit 143' TERM
      cat >"$input" || exit 1
      ;;
    esac
    run() {
      if [ -n "$input" ]; then "$@" <"$input"; else "$@"; fi
    }

    had=
    if can_run "$orig"; then had=1; fi
    names=$(
      LC_ALL=C
      export LC_ALL
      for f in "$dir/hooks.d/$hook"/*; do
        if can_run "$f"; then printf '%s\\n' "${f##*/}"; fi
      done
    )
    IFS='
    '
    set -f
    for name in $names; do
      if can_run "$dir/hooks.d/$hook/$name"; then
        run "$dir/hooks.d/$hook/$name" "$@" || exit $?
      fi
    done

    if can_run "$orig"; then
      run "$orig" "$@" || exit $?
    elif [ -n "$had" ]; then
      run "$0" "$@" || exit $?
    fi
    exit 0

    """.utf8)

    /// Asks the app whether another agent holds a staged file. Only exit status 1 refuses: a missing
    /// CLI, an older one without this verb (2), an app that is down or a crash must not stop commits.
    public static let commitGuard = Data("""
    #!/bin/sh
    # Flight Deck's commit guard: refuses a commit of a file that another agent is editing.
    [ -n "${FLIGHT_DECK_SESSION_ID:-}${CODEX_THREAD_ID:-}" ] || exit 0

    can_run() { [ -f "$1" ] && [ -x "$1" ]; }

    cli=${FLIGHTDECK_CLI:-}
    can_run "$cli" || cli=$(command -v flightdeck)
    can_run "$cli" || cli='/Applications/Flight Deck.app/Contents/MacOS/flightdeck'
    can_run "$cli" || exit 0

    "$cli" lock check --staged </dev/null
    [ $? -ne 1 ]

    """.utf8)

    /// Runs `<original>/<hook>` just as git would have, and for pre-commit the guard first.
    /// `original` is written into the script, not read when it runs: Remove may come in between.
    public static func dispatcher(_ hook: String, original: String) -> Data {
        let guardLines = hook != "pre-commit" ? "" : """
        guard=${0%/*}/\(guardPath)
        if [ -f "$guard" ] && [ -x "$guard" ]; then
          "$guard" || exit $?
        fi

        """
        return Data("""
        #!/bin/sh
        # Flight Deck's hook dispatcher: passes \(hook) to the repository's own hooks folder.
        \(guardLines)hook=\(quoted(original))/\(hook)
        if [ -f "$hook" ] && [ -x "$hook" ]; then
          exec "$hook" "$@"
        fi
        exit 0

        """.utf8)
    }

    /// `s` as one sh word.
    static func quoted(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
