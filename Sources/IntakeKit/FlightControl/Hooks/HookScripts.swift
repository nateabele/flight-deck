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

    /// git runs a hook of any other name when a tool asks it to, so any executable in the folder may be
    /// one. Not `original`, which is Flight Deck's, nor a name with a dot: `pre-commit.sample`, `lib.sh`.
    /// A disk may not tell `Pre-Commit` from `pre-commit`.
    static func mayBeHook(_ name: String) -> Bool {
        !name.contains(".") && !(clientHooks + rareHooks + ["original"]).contains(name.lowercased())
            && !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    static let guardPath = "hooks.d/pre-commit/50-flight-deck-guard"
    /// What a runner and a dispatcher are known by, however they have been edited: each is in the script's
    /// own code, so that taking out the comments, or adding a line, leaves it. No hook of the user's has it.
    private static let runnerMark = "flight-deck-hook-runner-7b1d52c4"
    private static let dispatcherMark = "flight-deck-hook-dispatcher-7b1d52c4"
    private static let dispatcherComment = "# Flight Deck's hook dispatcher"

    /// A runner, as Flight Deck wrote it or edited since. `ShippedScripts` knows which.
    static func looksLikeRunner(_ data: Data) -> Bool { data.range(of: Data(runnerMark.utf8)) != nil }

    /// A dispatcher, the same; the first ones had only a comment. Anything else in Flight Deck's folder was
    /// put there by another tool that asked git where hooks go.
    static func isDispatcher(_ data: Data) -> Bool {
        data.range(of: Data(dispatcherMark.utf8)) != nil || data.starts(with: Data("#!/bin/sh\n\(dispatcherComment)".utf8))
    }

    /// - The hook's name is written in, not taken from the file's own. Other tools rename the hook they
    ///   find (`pre-commit.legacy`) and run it from theirs; by that name there would be nothing to run.
    /// - One of those names is `.orig`, so an `.orig` that is a runner is this one, or a copy: running it
    ///   would never end. So would taking this file for another. It is looked for in the whole file, and
    ///   with no program but the shell: whatever has been added to it, and wherever, the mark is there.
    /// - `names` is listed in C order, in a subshell, so no script sees a changed locale.
    /// - Remove can take this runner out while it waits on a script. It puts the hook that was
    ///   `.orig` where this runner was, then deletes `.orig`. So at the end, if this file is no longer
    ///   the runner, it is the hook, and it has not run. An `.orig` that went any other way fails:
    ///   skipping it would let a commit through unchecked.
    public static func runner(_ hook: String) -> Data { Data("""
    #!/bin/sh
    # Flight Deck's hook runner. It runs each script in hooks.d/\(hook), in name order,
    # then \(hook).orig, and stops at the first that fails.
    hook=\(hook)
    case $0 in
    */*) dir=${0%/*} ;;
    *) dir=. ;;
    esac
    orig=$dir/$hook.orig

    can_run() { [ -f "$1" ] && [ -x "$1" ]; }
    is_runner() {
      while IFS= read -r line || [ -n "$line" ]; do
        case $line in
        *\(runnerMark)*) return 0 ;;
        esac
      done 2>/dev/null <"$1"
      return 1
    }
    has_orig() { can_run "$orig" && ! is_runner "$orig"; }
    had=
    if has_orig; then had=1; fi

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

    if has_orig; then
      run "$orig" "$@"
      exit $?
    fi
    if ! is_runner "$0" && can_run "$0"; then
      run "$0" "$@"
      exit $?
    fi
    if [ -n "$had" ]; then
      echo "Flight Deck: the git hooks changed while they were running. Try again." >&2
      exit 1
    fi
    exit 0

    """.utf8) }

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
    ///
    /// A relative `original` is relative to the checkout the hook runs in, with one exception. When
    /// `git worktree add` runs post-checkout, the hook starts in the new worktree, but git takes it
    /// from the checkout that the command ran in. That one is not known here, so it is the main
    /// checkout's. Only `worktree add` gives an all-zero first argument with no `GIT_DIR`.
    public static func dispatcher(_ hook: String, original: String) -> Data {
        var lines = ["#!/bin/sh", "\(dispatcherComment): passes \(hook) to the repository's own hooks folder.", ": \(dispatcherMark)"]
        if hook == "pre-commit" {
            lines += [
                "guard=${0%/*}/\(guardPath)",
                #"if [ -f "$guard" ] && [ -x "$guard" ]; then"#,
                #"  "$guard" || exit $?"#,
                "fi",
            ]
        }
        lines.append("hook=\(quoted(original))/\(word(hook))")
        if hook == "post-checkout", !original.hasPrefix("/") {
            lines += [
                #"case "${GIT_DIR:-}${1:-x}" in"#,
                "*[!0]*) ;;",
                "*)",
                "  main=$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null)",
                #"  main=${main%/.git}/$hook"#,
                #"  if [ -f "$main" ] && [ -x "$main" ]; then hook=$main; fi"#,
                "  ;;",
                "esac",
            ]
        }
        lines += [#"if [ -f "$hook" ] && [ -x "$hook" ]; then"#, #"  exec "$hook" "$@""#, "fi", "exit 0", ""]
        return Data(lines.joined(separator: "\n").utf8)
    }

    /// The folder that a dispatcher passes `hook` on to; nil when its text does not say.
    static func target(of data: Data, hook: String) -> String? {
        let start = "hook='", end = "'/\(word(hook))"
        for line in String(decoding: data, as: UTF8.self).components(separatedBy: "\n") where line.hasPrefix(start) {
            guard line.hasSuffix(end), line.count >= start.count + end.count else { return nil }
            return line.dropFirst(start.count).dropLast(end.count).replacingOccurrences(of: "'\\''", with: "'")
        }
        return nil
    }

    private static func word(_ hook: String) -> String {
        hook.unicodeScalars.allSatisfy { $0.isASCII && ($0.properties.isAlphabetic || "0"..."9" ~= $0 || $0 == "-") } ? hook : quoted(hook)
    }

    /// `s` as one sh word.
    static func quoted(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
