# Agent settings: where a live tab's model, effort and mode can be read and changed

Probed 2026-11-26 against live TUIs in throwaway homes: claude 2.1.332, codex 0.172.0,
grok 1.0.77, agy 1.5.18, OpenCode 1.18.34. The phone's session sheet shows these settings,
read only (`SessionStore.agentSettings`, parsers in
`Sources/IntakeKit/FlightControl/AgentSettingsParsers.swift`). This file records what the
probes found, including the change paths nothing uses yet.

"Live" means the source follows a change made in the TUI with no turn after it.

## Read

| Agent | Model | Effort | Mode | Live source used |
|---|---|---|---|---|
| claude | status line stdin `.model.id`/`.display_name` (~0.1 s) | status line `.effort.level` (~0.3 s) | **screen only**: footer `⏵⏵ accept edits on` etc. | `statusline.sh` writes `<tab>.settings.json`; footer for the mode; transcript fallback |
| codex | rollout `event_msg` `thread_settings_applied` `.thread_settings.model` (<1 ms) | `.reasoning_effort` | `.collaboration_mode.mode` (`plan`/`default`), plus `approval_policy` and `active_permission_profile.id` | rollout tail (`turn_context` too, per turn) |
| grok | `summary.json` `.current_model_id` (~0.2 s) | `summary.json` `.reasoning_effort` | **screen**: border `Grok 4.7 (high) · plan ─╯`; files hold plan (`plan_mode.json`) and always-approve (`events.jsonl` `yolo_toggled`), never auto-review | summary + border; files as fallback |
| gemini | **screen**: footer `[mode · ]Gemini 3.8 Flash · low` | same | same; no mode label = default | footer; `transcript_full.jsonl` `PLANNER_RESPONSE.model` slug after a turn |
| opencode | **screen**: composer line `Reviewer auto · <model> <provider> · low` | same (variant) | agent and auto-approve, same line | footer; `GET /session/:id` (last prompt's) as fallback |

Gaps that are not ours to close:

- claude: no hook and no file sees a Shift+Tab until the next prompt (`user.permissionMode`, hook
  `permission_mode`). Plan mode can switch the model (haiku → sonnet) and back.
- grok and gemini: `/model`, `/effort` (and gemini's `/config`) rewrite the user's GLOBAL config
  (`config.toml`, `settings.json`), so those files are never a per-tab reading.
- opencode: a TUI change reaches the server only with the next prompt; auto-approve is in the
  TUI's memory alone.
- gemini: agy 1.5 added a fourth mode, `auto`, now its default; the cycle is default →
  accept-edits → auto → plan. A resume restores neither mode nor model.

## Change (not used yet)

| Agent | Model | Effort | Mode |
|---|---|---|---|
| claude | type `/model <alias>`: applies at once idle; mid-turn opens a `Switch model?` dialog. Also saves as the default for new sessions | type `/effort <level>`: at once, idle or mid-turn (the running turn keeps its effort); also saved as default except `max` | Shift+Tab (`\x1b[Z`), cycle auto → manual → acceptEdits → plan (→ bypass when launched with `--allow-dangerously-skip-permissions`); applies mid-turn. `/plan` works idle |
| codex | `thread/settings/update` (experimentalApi) on the shared daemon: model, effort, approvalPolicy, sandboxPolicy, `collaborationMode`; the TUI follows in ~50 ms. `turn/start` overrides also persist. `thread/resume` overrides on a loaded thread are ignored. Typing `/model` through `CodexTextChannel` would reach the model as a message | same | same request (`collaborationMode: {mode, settings}`) |
| grok | `/model <id> [window] [effort]` | `/effort low\|medium\|high\|xhigh` | `/plan`, `/auto`, `/always-approve` (toggles), Ctrl+O, Shift+Tab. `--permission-mode plan` works on 1.0.77 (the `GrokOptions` note about 1.0.30 is stale) |
| gemini | `/model <slug>` + Enter | `/effort` (slider) | Shift+Tab; writes nothing to disk |
| opencode | `POST /tui/publish {"type":"tui.command.execute","properties":{"command":"model.list"}}` opens the picker; or send the prompt with `prompt_async` carrying `model` | `variant.cycle` through `/tui/publish` | `agent.cycle` / `agent.cycle.reverse`, `permission.mode` (a toggle) through `/tui/publish`; these reach every TUI on that directory, not one session |
