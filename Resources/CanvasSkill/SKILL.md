---
name: flightdeck-canvas
description: Create and iteratively edit persistent visual mockups and design previews in Flight Deck Canvas.
---

Use the app-owned Canvas for visual mockups and design previews. It requires the user's
native opt-in in Settings → Devices → Canvas. If disabled, explain that action and stop
mutating; never set preferences, auto-enable it, or bypass local-control flags. Once enabled,
normal discovery and requested preview work need no additional approval.

Read [commands](references/commands.md) for the current create/open/status/read/apply/stream/export
recipes. Read [kit recipes](references/kit.md) when authoring Apple-style controls.
Read [checkpoints and restore](references/checkpoints.md) for immutable scoped captures and
previewed subtree restores, Back/Forward, fork and selective branch adoption through the
mounted History panel or `canvas apply`. Comments/delivery and project adapters are not
implemented.

No Node server is needed. Native registration binds the canvas to the originating tab and
issues the writer lease internally. Never supply an engine instance/generation as a producer
argument. Cached skill text grants no native authority after Canvas is disabled.
