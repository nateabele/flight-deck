# Modification Guard Reference

## Purpose

`fdindex guard` is the PreToolUse hook. It sends Glob and Grep in an indexed project to the index
tools, and requires a risk acknowledgement before an edit of a load-bearing file.

## Denials

The hook answers on stdout with a `hookSpecificOutput` object whose `permissionDecisionReason` is
plain text (there is no embedded JSON payload to parse):

```json
{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"STOP: `src/server/mod.rs` is load-bearing (PageRank 0.1200 >= 0.0500, blast radius 34 >= 10). Run `flightdeck index impact /abs/repo/src/server/mod.rs` in Bash (same as `fdindex impact /abs/repo/src/server/mod.rs`; or the index's impact tool with file_path=\"/abs/repo/src/server/mod.rs\", if you have it) FIRST to review direct and transitive importers, then retry the edit. Opt out: `FLIGHTDECK_INDEX_GUARD_DISABLE=1`. Hot symbols in this file: serve (pr=0.210), route (pr=0.101)."}}
```

1. **Glob / Grep in a project whose index is ready**: `STOP: this project has a code index. Run `flightdeck index map` ...`
   (Glob, and Gemini's `grep_search`) or `... Run `flightdeck index grep PREFIX` ...` (Grep). Run the
   named command (or the matching index tool), or `rg` through Bash for non-code text.
2. **Load-bearing edit** (`Edit`, `Write`, `MultiEdit`; Gemini's `replace`, `write_file`): the file's
   PageRank is at least `FLIGHTDECK_INDEX_GUARD_PAGERANK_MIN` or its blast radius (files that transitively
   import it, in its own view) is at least `FLIGHTDECK_INDEX_GUARD_BLAST_MIN`, and no acknowledgement is
   fresh. Run the `flightdeck index impact` command in the message (or the index's impact tool, if you
   have it), then retry.

A file the index does not know (a new file, a README, an unsupported language) is never guarded.

## Acknowledgements

`flightdeck index impact FILE` and the index's impact tool each write one every time they run: `<worktree>/.qartez/acks/<fnv1a64(relative path)>`,
content `<unix seconds>\n<relative path>\n`; its age is the file's mtime and it lasts
`FLIGHTDECK_INDEX_GUARD_ACK_TTL_SECS` (600). It belongs to that file in that worktree: acknowledging a file in
one worktree does not unlock the same path in another.

## When the index is not available

The guard never blocks an agent because the index is down. If the daemon is not running or does not
answer, or the project's view is still being built, the call is allowed and a line on stderr says
why (`fdindex guard: the index daemon is not running (...); allowing Edit`). Treat that as the
`UNAVAILABLE` signal: use rg and `Read`.

## Recovery

1. Read the `permissionDecisionReason`.
2. Routing denial: run the command it names.
3. Load-bearing denial: run the `flightdeck index impact` command it names (or the index's impact tool,
   if you have it), then retry the edit.
4. Mutators (`qartez_replace_symbol`, `qartez_rename`, ...) are not subject to the gate.

## Environment variables and flags

`--pagerank-min`, `--blast-min`, `--ack-ttl-secs` and the `FLIGHTDECK_INDEX_GUARD_*` variables in
`runtime-contract.md` (the old `QARTEZ_GUARD_*` names still work). `--db` and `--project-root` are accepted: `--db` is ignored, `--project-root`
only stands in for a missing `cwd`.
