---
name: code-index
description: Ask Flight Deck's machine-wide code index with `flightdeck index` (or `fdindex`) - where a symbol is defined, who uses it, what a change could break, which tests to run, dead code, safe renames and moves. Use for code exploration and impact analysis in Elm, Rust, TypeScript/JavaScript, Elixir, Swift and Python before reaching for grep, and before editing a file other code depends on.
---

# The code index

One daemon on this machine indexes every repository and worktree on it. `flightdeck index <command>`
and `fdindex <command>` are the same client; use either from the shell. Nothing is configured per
project: the first query about a repository starts its index. If your session also lists the index
commands as tools (find, grep, refs, impact, …), they are the same commands with the same arguments.

## When to use it

| You want | Command |
|---|---|
| where a symbol is defined | `flightdeck index find NAME` (qualified: `Type.method`, `mod::fn`) |
| symbols by name prefix | `flightdeck index grep PREFIX` (`--regex`; `--search-bodies` for text inside code) |
| a symbol's source, or a file slice | `flightdeck index read SYMBOL` or `read FILE --start-line N --end-line M` |
| a file's structure | `flightdeck index outline FILE` |
| every use of a symbol | `flightdeck index refs SYMBOL` (`--transitive`) |
| callers and callees | `flightdeck index calls NAME` (`--direction`, `--depth`) |
| imports and importers | `flightdeck index deps FILE` |
| what a change could break | `flightdeck index impact FILE` |
| what my uncommitted edits break | `flightdeck index impact --pending` |
| the important files of a repository | `flightdeck index map` |
| size and shape | `flightdeck index stats [FILE]` |

Use `rg` and plain file reads for YAML, HCL, Dockerfiles, Markdown and other non-code text, and when
the index says it is unavailable (below).

Flags map to arguments by name: `--file-path x` is `file_path`, `--include-tests` is
`include_tests`. `--json` prints the raw reply. `flightdeck index <command> --help` lists the rest.

## Analyses

`flightdeck index analyze <report>`:

- `unused`: exports nothing references. `--file-path` narrows to a file or directory.
- `cochange --file-path F`: files that change in the same commits as F.
- `context --files A,B --terms word`: files related to a task.
- `hierarchy --symbol T`: what T derives from and what implements or extends it.
- `diff_impact`: what the uncommitted changes could break, and the tests to run.
- `hotspots`: files by churn times size.

`flightdeck index analyze help` prints every report's parameters.

## Reading results

- **The first line is `view: <worktree> (repo <name>, base <commit>, clean | dirty N files)`.** It
  names the checkout that answered. Check it when you work in a worktree. A worktree is indexed by
  itself, at once, including edits you have not committed.
- **Every path is absolute.** You can ask about any path: absolute, relative to your directory, or in
  another repository (`../other-repo/src/x.ts`).
- **Rows are ordered by nearness to your work.** `find`, `grep`, `refs`, `calls` and `impact` put rows
  close (in the import graph) to your changed files and the files you read recently first, so a cut
  list keeps what is next to your work. `--near FILE_OR_SYMBOL` sets the seeds yourself;
  `--near none` turns the ordering off.
- **Dependencies resolve to package symbols.** A reference into an npm package, a Rust crate or std,
  an Elm or Elixir package, or the Apple SDK (Swift) names that package's version and symbol, for
  example `vitest@3.2.7 vitest.globalExpect` or `macosx@26.5 Foundation.UUID`. Do not grep
  `node_modules` or `~/.cargo` for them. An uncommitted change to a manifest or lockfile is seen
  after the next commit.
- **Linked repositories are followed.** Imports through Cargo path dependencies, `mix.exs` `path:`,
  `package.json` `file:`/`link:`/workspaces, tsconfig `paths` and Elm source directories cross into
  the other repository. `refs`, `calls`, `deps` and `impact` list uses on both sides, tagged
  `[view: …]`. `stats` lists each link.

## Changing code with the index

`rename`, `move`, `safe_delete`, `rename_file`, `replace_symbol`, `insert_before_symbol` and
`insert_after_symbol` edit by symbol and rewrite the imports and references they affect.

1. Run the command without `--apply`. It prints a preview diff and writes nothing.
2. Read the diff. Then run the same command with `--apply`.
3. Run `refs` again, and the project's build or tests.

Example: `flightdeck index rename --old-name parseRow --new-name parseLine --file-path src/csv.ts`.

- A change writes only into the checkout that holds the file you name. If that is not your
  worktree, the answer says so.
- A rename, move, delete or file rename that would break another checkout that links to this one is
  refused. The refusal lists the sites in each checkout. To change them too, repeat the command with
  `--views <path>` for each checkout named in the refusal (Rust refuses `move` and `rename_file`
  across repositories).
- Use your own editor tool for import blocks, partial lines, config values and edits inside one
  function.

Before you edit a file many others import, run `flightdeck index impact FILE` and read the blast
radius. A hook can deny an edit of such a file until you have done so; the denial names the command.

## States

| You see | Do |
|---|---|
| a normal result | work normally |
| `index: building, N of M files` on the view line | the answer is partial; ask again shortly |
| `state: BUILDING` | not indexed yet; retry shortly |
| `state: UNAVAILABLE` (exit 3) | use `rg` and file reads; tell the user once; `flightdeck index status` says why |
| `state: BAD_REQUEST` | fix the command |
| `state: VERSION_MISMATCH` | `flightdeck index stop`, then retry |
| `state: ERROR` | read the message |

A hook may deny a built-in search or glob tool in an indexed project and name an index command
instead. That is a routing signal: run the named command. Exit 127 from `flightdeck index` means no
`fdindex` is installed; use `rg`.
