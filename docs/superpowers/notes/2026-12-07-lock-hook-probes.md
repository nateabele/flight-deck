# What each harness's pre-edit hook sends and accepts

Probed 2026-12-07 for Flight Deck's file locks. Each claim is marked:

- **VERIFIED**: seen in a live run of that CLI.
- **DOCUMENTED**: from the CLI's own docs or binary. Not run.
- **UNVERIFIED**: not known. The fallback applies.

## Rulings

| Harness | Edit tools | Path | Deny | Ruling |
|---|---|---|---|---|
| Codex 0.174.0 | `apply_patch` (VERIFIED) | Headers of the patch in `tool_input.command` (VERIFIED) | Exit 2, text on stderr (VERIFIED) | **Wire the hook.** No fallback is needed |
| agy 1.5.25 | `write_file`, `edit_file` (VERIFIED) | `toolCall.args.Path` (VERIFIED) | Exit 0, `{"decision":"deny","reason":"…"}` on stdout (VERIFIED) | **Wire the hook.** To pass, print **nothing** and exit 0. **Never print `{}`: it denies the edit.** Never print `allow` |
| Grok 1.0.30 | `search_replace` (DOCUMENTED) | `toolInput.file_path` (UNVERIFIED) | Exit 0, `{"decision":"deny","reason":"…"}` on stdout (DOCUMENTED) | **Wire the hook.** Filter in the CLI, not in the matcher |
| Claude 2.1.339 | `Edit`, `Write`, `MultiEdit`, `NotebookEdit` (DOCUMENTED) | `tool_input.file_path`, `notebook_path` for `NotebookEdit` (DOCUMENTED) | Exit 2, text on stderr (DOCUMENTED) | **Wire the hook.** Whether `/reload-plugins` loads it is UNVERIFIED: running tabs get locks after their next restart |

## Codex

Live runs used a private `codex app-server --stdio` with the normal home, and an ephemeral thread
whose `thread/start` carried `config.hooks`.

**Does `PreToolUse` fire for `apply_patch`?** Yes (VERIFIED). `tool_name` is `apply_patch`. The hook
runs before the `item/started` file change.

```json
{"session_id":"<thread>","turn_id":"<turn>","transcript_path":null,"cwd":"<repo>",
 "hook_event_name":"PreToolUse","model":"<model>","permission_mode":"bypassPermissions",
 "tool_name":"apply_patch",
 "tool_input":{"command":"*** Begin Patch\n*** Update File: <repo>/a.txt\n@@\n-alpha\n+beta\n*** Add File: <repo>/b.txt\n+x\n*** End Patch"},
 "tool_use_id":"exec-<id>"}
```

**Which key holds the patch?** `tool_input.command` (VERIFIED). One patch can name many files. The
headers are `*** Add File: `, `*** Update File: `, `*** Delete File: ` and `*** Move to: `; `Delete`
was not seen in a run. A path is absolute or relative to `cwd`: both were seen. A rename needs both
of its paths. `tool_input.command` is also the key for `Bash`, so check `tool_name` first.

**Is a subagent's `session_id` its own?** No: it is the **parent's** thread (VERIFIED). The
subagent's own thread is in `agent_id`, which the parent's payload does not have. The subagent
inherits the thread's hooks. So `session_id` finds the tab for both, and the "no parent key"
fallback is not needed. A subagent that starts another subagent was not run.

```json
{"session_id":"<parent thread>","turn_id":"<turn>","agent_id":"<subagent thread>","agent_type":"default",
 "transcript_path":null,"cwd":"<repo>","hook_event_name":"PreToolUse","model":"<model>",
 "permission_mode":"bypassPermissions","tool_name":"apply_patch",
 "tool_input":{"command":"*** Begin Patch\n*** Update File: a.txt\n*** Move to: c.txt\n@@\n-alpha\n+beta\n*** End Patch"},
 "tool_use_id":"exec-<id>"}
```

**Does exit 2 stop the edit?** Yes (VERIFIED). The file did not change and there was no file-change
item. The model quoted the text back. Codex wraps it:
`Command blocked by PreToolUse hook: <stderr>. Command: <the whole patch>`.

**Does the trust flow take a `preToolUse` entry?** Yes (VERIFIED in a scratch home with no login).

- `hooks/list` gives it as `source: sessionFlags`, `handlerType: command`, `eventName: preToolUse`,
  `trustStatus: untrusted`, with key `/<session-flags>/config.toml:pre_tool_use:0:0`.
- The same `config/batchWrite` edit made it `trusted`. It stayed `trusted` after archive, unarchive
  and resume. The resumed `--remote` TUI showed no review prompt. An untrusted thread showed none
  there either, so the evidence is the trust status, not the screen.
- A trusted hook ran, with no request to the client.

**For the wiring**

- `trustEdits` accepts only `userPromptSubmit` and one command. Widen both checks.
- `sessionParams` merges `hooks` as one key and keeps the first value. Put both events in one table.
- Shell edits arrive as `tool_name: Bash`. The hook does not see their paths; the guard does.

## agy

Live runs used `agy -p` in a scratch repository with a project `.agents/hooks.json`.

**Which tools edit files?** `write_file` and `edit_file` (VERIFIED on two Gemini models and one Claude
model). The names in the plan (`write_to_file`, `replace_file_content`,
`multi_replace_file_content`) did not appear, even when the prompt asked for them by name. They are
still in the binary, so match them too; their path key is UNVERIFIED (the binary suggests
`TargetFile`).

**Which key names the file?** `toolCall.args.Path` (VERIFIED), absolute in every run. One call edits
one file; several edits to it arrive as `Edits`.

```json
{"conversationId":"<id>","rootConversationId":"<id>","stepIdx":3,"hookEventName":"PreToolUse",
 "cwd":"<repo>","workspacePaths":["<repo>"],"modelName":"<model>","lastUserInput":"<prompt>",
 "transcriptPath":"<path>","artifactDirectoryPath":"<path>",
 "toolCall":{"id":"<id>","name":"edit_file","args":{"Path":"<repo>/a.txt","Target":"one","Replacement":"1"}}}
```

`write_file` args are `Path`, `Content` and sometimes `Overwrite`. A multiple edit is `edit_file`
with `Path` and `Edits: [{"Target","Replacement"}]`.

**Does empty stdout with exit 0 pass?** Yes (VERIFIED). With no permission rule, the edit ran. With an
`ask` rule on `write_file`, the run was refused exactly as it was with no hook, so empty output does
not approve the tool either.

**What does `{}` do?** It **denies** (VERIFIED):
`tool call denied by pre-tool hook: `, with no reason. The plan's fallback (print `{}`) is wrong.

**Does `{"decision":"deny","reason":"…"}` stop it?** Yes (VERIFIED). The file did not change, and the
model saw `Encountered error in tool execution: tool call denied by pre-tool hook: <reason>`.

## Grok

From the CLI's bundled hooks guide (DOCUMENTED):

```json
{"hookEventName":"pre_tool_use","hook_event_name":"PreToolUse","sessionId":"<id>","cwd":"<repo>",
 "workspaceRoot":"<repo>","permissionMode":"default","toolName":"run_terminal_command",
 "toolInput":{"command":"npm test"},"toolUseId":"<id>","toolInputTruncated":false}
```

- A `deny` blocks at any exit code. Exit 2 also denies, with the first stderr line as the reason.
- Empty stdout with exit 0 passes. A failed hook, or one over its timeout (5 s by default), passes.

## Claude

`/reload-plugins` and a new `PreToolUse` group: UNVERIFIED. The fallback applies.
