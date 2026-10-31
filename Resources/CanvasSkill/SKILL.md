---
name: flightdeck-canvas
description: Create and iteratively edit persistent visual mockups and review element comments in Flight Deck Canvas.
---

Use the app-owned Canvas for visual mockups and design previews. It requires the user's
native opt-in in Settings → Devices → Canvas. If disabled, explain that action and stop
mutating; never set preferences, auto-enable it, or bypass local-control flags. Once enabled,
normal discovery and requested preview work need no additional approval.

Read [commands](references/commands.md) for the current create/open/status/read/apply/stream/export
recipes (including streaming many small edits). Read [kit recipes](references/kit.md) when authoring Apple-style controls.
Read [checkpoints and restore](references/checkpoints.md) for immutable scoped captures and
previewed subtree restores, Back/Forward, fork and selective branch adoption through the
mounted History panel or `canvas apply`. Read [comments and feedback](references/feedback.md)
when reviewing user comments, replying/resolving threads, or explaining Send comments and
Revise selection. Read [project](references/project.md) when the user's tokens or components
should shape a mockup, when the user wants to see their real prebuilt components in an isolated
view, or when you need an HTML escape hatch.

No Node server is needed. Native registration binds the canvas to the originating tab and
issues the writer lease internally. Never supply an engine instance/generation as a producer
argument. Cached skill text grants no native authority after Canvas is disabled.
