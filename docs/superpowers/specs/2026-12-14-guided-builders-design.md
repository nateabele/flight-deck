# Guide: Flight Deck for semi-technical builders

Status: approved 2026-12-14; Plan 1 built. Builder check done; its open questions were answered by the
maintainer (decisions 6–9) or settled as designer's calls.

## Why

Flight Deck is built for an engineer who runs many agents. The same machinery can carry a
semi-technical person who is not an engineer, such as a founder, a PM or a domain expert, from an idea to a product
that runs in production: Flight Control plans and builds, the Needs queue holds what only a human can
give, cloud infra hosts do heavy compute, and `/chrome` drives websites. What is missing is the layer
that does the engineer's job around the code. That job is to choose a sane stack, set up the repo, CI/CD
and accounts, run a disciplined release process, and keep the architecture and security on the rails.
It must do this without asking the person questions they cannot answer and should not have to.

## Intent

A person who says "I am not a developer" at first run gets a guided Flight Deck. They describe what
they want, confirm one short direction brief, and from then on the agent does everything an agent can
do. The person is interrupted only for the things an agent physically or legally cannot do, and for new
recurring costs. Those interruptions are batched in the Needs queue, never asked mid-chat.

## Decisions the maintainer made

1. **Surface.** Start with guided skills, plus tools that pair with them where a skill needs one.
   A *tool* is a helper script or an executable binary that ships inside Flight Deck. A tool does
   the mechanical part of a job the same way every time, so a skill's prose does not have to
   (§2a). A guided window mode may come later. A first-run form asks whether the person is a developer and
   turns the guided skills on to match.
2. **Approach A.** One conversational tab is where the person talks. It can run any agent Flight Deck
   supports. A `guide` skill pack
   does the work, backed by the bundled tools in §2a. The agent hands feature-sized work to a Flight
   Control intake by itself. It is not "every request is an intake" (B), and it is not a guided
   window first (C).
3. **Stacks.** A small curated catalog, not one stack and not free choice. The first catalog has five
   entries: web app, static/marketing site, mobile app, automation/scripts, and a Python stack for
   data-intensive work.
4. **Secrets.** A Keychain vault that Flight Deck owns. This **reverses** the human-needs spec's
   non-goal ("Flight Deck does not become a secrets manager", 2026-11-29) for guided projects.
5. **Interrupts.** After the direction is confirmed, only two things reach the person:
   - what an agent cannot do: CAPTCHA, 2FA, card entry, accepting terms, ID checks, an OS password
   - any new recurring cost

   Both are batched in the Needs queue.
6. **GitHub Pro through a `spend` Need.** Guided repos are private. Branch protection on a private
   repo needs GitHub Pro (about 4 USD a month), so bootstrap raises it as one `spend` Need. Until the
   person approves it, enforcement is local only: the rails hooks and `guide-ship`'s merge gate (§8).
7. **Free while building, paid at launch.** The person builds and previews on free tiers. A "go live
   for real users" milestone raises the paid upgrades that a real product needs, as one batched
   `spend` Need. Examples are Vercel Pro, because Hobby is for non-commercial use, and Supabase Pro,
   because free projects pause after about a week idle.
8. **The target is the Claude Max plan, for `/chrome`.** The sign-up helper needs `/chrome`, so it
   needs a claude account. `guide-setup` checks that account's plan, and raises a `spend` Need to
   upgrade when the plan is lower. For every other agent, setup only checks that the account works.
9. **Metered costs get one budget ceiling.** One `spend` Need approves a monthly ceiling per project,
   wired to `BudgetSettings`. This covers cloud infra hours and APIs billed by usage. Runs inside the
   ceiling raise nothing. Crossing it raises a new `spend` Need. Claude usage itself is not counted.
10. **Every agent except for `/chrome`.** Everything other than `/chrome` works with every agent
    Flight Deck supports: the guide tab, swarm workers, skills, tools, the ask-gate, the rails and the
    vault. Only the browser work needs claude, and it runs in a claude helper tab (§7).

## Goals

- A person who is not a developer goes from a first launch to a deployed product on one catalog stack
  with a working CI/CD pipeline. They type nothing into a terminal except the chat with their agent.
- After the direction brief is confirmed, every interruption in a guided session is a Need of an
  allowed kind (see §6). A question about anything an agent can decide or do counts as a defect.
- Every guided repo ships with its stack's rails: CI checks, branch protection, secret scanning and
  dependency audit, plus the architecture rules its agents follow. No change merges past a failing
  check.
- A key fetched from a dashboard is never committed, never printed in a tab, and reaches every place
  that needs it: the local dev environment, CI, hosting and swarm agents.

## Non-goals

- A guided window or other new native UI in this project. The first-run form and the Needs badge
  outside the swarm header are the only native UI.
- A `/chrome` substitute for agents other than claude. Browser work always goes to a claude helper
  tab (§7).
- Stacks beyond the five. Nothing in the design should make a sixth stack hard to add.
- Team or multi-user projects. One person, one Mac, their own accounts.
- Running an LLM in CI. The rails review runs locally on the person's own account.

## Anti-goals (failure even if it technically works)

- **The interrogation.** A guided agent that asks "which database would you like?", "should I
  commit this?" or "want me to deploy?" has failed, even if the person can answer.
- **Silent drift.** An agent that decides without telling has also failed. Every decision it makes
  in place of a question is written down where the person can read it and reverse it.
- **The nagging queue.** Needs that an agent could have handled, or one Need per CAPTCHA as each
  arrives, make the person stop reading the queue.
- **Security theater for beginners.** Rails that a beginner's agent can switch off to get green, such
  as deleting a failing check, skipping a hook or widening a database policy, are worse than none.
- **A leaky vault.** A key in a commit, a log, a CI output or a tab's scrollback.

## Constraints and facts the design relies on

- **Bundled executables already ship beside the app.** `flightdeck` and `fdindex` are embedded in
  `Contents/MacOS` through `project.yml` (`destination: executables`, with a build-phase script for
  `fdindex`). `fd-guide` follows the same pattern.
- **Each agent has a hook mechanism of its own, and none is the same as claude's.** Claude runs plugin
  `hooks.json`. Codex takes hooks in its `config` on `thread/start` and `thread/resume`
  (`CodexSwitchAccountHook`). Grok reads `$GROK_HOME/hooks/flightdeck.json` (`GrokHomeFiles`). Gemini
  (agy) reads a managed plugin under `~/.gemini/config/plugins/`. OpenCode is configured through
  `OPENCODE_CONFIG_CONTENT`. Which events each one can *block before a tool runs* is not yet known
  for every agent. `scripts/test-adapters.sh` is where that gets measured.
- **Every agent already has the channels Flight Deck uses to steer a tab.** `textChannel` types a
  turn, `dialogDriver`/`promptResponder` answer a dialog, and the session status pipeline sees a turn
  end. That is enough for a gate that does not depend on any agent's hooks (§6).
- **Skills and orientation reach every agent from one folder.** `Resources/ClaudePlugin/`, delivered
  per agent as the table in ARCHITECTURE.md "Agent skills and the session-start orientation" shows.
  `CodexBundledSkillTests` fails when a skill folder is not given to the other agents, so guided
  skills cannot simply be added to `skills/` (§1).
- **Claude launch flags are a preference catalog.** `ClaudeFlagCatalog.swift` covers `--chrome`
  (:155), `--permission-mode` including `auto` and `bypassPermissions` (:91), and `--plugin-dir`
  (:138), and `SessionStore` adds the bundled plugin as an ordinary `--plugin-dir` entry (:607).
- **Needs are built.** Need beads are deferred `need`/`need:<kind>` beads with an `fd-need` block and
  an optional `env` or `command` probe. Probes run under zsh in the agent's environment (`84a9c691d`),
  and a project-level Needs popover hangs off the swarm header (`231fc5841`). Today a need is raised
  only by planning or by a swarm agent's `BLOCKED:`.
- **Flight Control can be driven end to end from a shell.** `flightdeck intake create|choose|answer|
  release`, `swarm start` and the rest, the same operations the phone uses.
- **Cloud infra hosts exist.** Bundled tofu presets, `CostModel`/`BudgetSettings`, a TTL and idle
  `Reaper`, and `SecretRedaction`, all reached through `flightdeck infra`.
- **`promptResponder` answers dialogs in code.** `SessionStore.answerPrompt` and `abortPrompt` consult
  it before any keystroke driver.
- **A working ask-gate already exists.** The maintainer's own `~/.claude-robot-summer-camp/hooks/
  stop-gate.py` blocks turns that end on an offer, on handing back a step the agent could run itself,
  or on an unverified success claim. `plan-gate.py` is its plan-mode counterpart. Both have been in
  daily use for weeks.
- **Agent environment.** A claude worker's environment comes from the leased account's
  `settings.json` `env` (`ClaudeProfile.environment`). Other agents get theirs through their
  adapter's `environment(for:)` and `launchEnvironment`. A vault key must appear on each of these
  paths (§10).

## Approaches considered

- **A. A conversational tab, a guide skill pack and a few verbs (chosen).** Small asks finish in
  seconds in the tab. Feature-sized work becomes an intake that the agent drives itself. Each piece can
  be tested alone, and a later guided window only renders state that these pieces already keep.
- **B. Every request is a Flight Control intake.** It is uniform and already reaches the phone. It is
  rejected because intakes are heavy for a one-line change, and because an intake's change-set review
  is itself a prompt to the person.
- **C. A guided window first.** It is rejected for now because it designs UI before the flows show
  what the UI needs.

## The design

### 1. Guided mode and first run

- **The preference.** `guidedMode` is a global preference, with a per-project override in project
  settings. A developer can guide one project, and a guided person can graduate a project. *(Designer's
  call.)*
- **The first-run form.** On the first launch with no `sessions.json`, a one-screen sheet asks "Do you
  write code?". There are three answers:
  - "Yes" turns guided mode off and changes nothing else.
  - "No" turns guided mode on.
  - "A little" also turns guided mode on, and sets `guide.explain = more`, which tells the skills to
    explain what they did in more depth.

  The form appears once, and Settings → General can change the answer later. *(As built, 2026-12-15:
  Settings → Agents, and a per-project "Guided" picker in Settings → Projects.)*
- **What guided mode turns on.**
  1. **A guide pack, delivered to every agent.** `Resources/GuidePlugin/` holds:
     - the guide skills (§2)
     - a guided orientation
     - a hooks manifest that is written once, agent-neutrally

     A new `AgentAdapter` capability, `guideInstaller`, delivers the pack to each agent the way it
     already receives the bundled skills and orientation:
     - claude: a second `--plugin-dir`
     - codex: skills in `CODEX_HOME`, hooks in the `thread/start` `config`
     - OpenCode: `skills.paths`, `instructions` and a plugin in `OPENCODE_CONFIG_CONTENT`
     - grok and agy: managed `flightdeck-guide-` folders in their homes

     Each translates the hooks manifest into that agent's own hook format, for the events that agent
     supports. Grok and agy have no per-session install, so their copy is installed in the home, and
     every guide skill and hook first runs `fd-guide brief status`, which does nothing outside a
     guided project. The pack follows the managed-folder contract (`flightdeck-` prefix, a digest
     sidecar, a folder the user edited left alone). It is kept apart from `ClaudePlugin/skills/`, so
     developer tabs never load it. `CodexBundledSkillTests` gets an explicit exclusion that names it.
     *(Designer's call.)*

     *As built, 2026-12-15.* There is no `guideInstaller` capability: `GuideLaunch` and `SessionStore`
     deliver the pack per agent, as ARCHITECTURE.md "Guided mode" tables. OpenCode gets `skills.paths`
     and a message that starts no turn, not an `instructions` entry or a plugin. Hooks exist for
     claude, codex and grok only; Flight Deck's own gate covers the rest.
  2. **A permission profile per agent.** A permission dialog is a prompt, so every agent runs a
     guided permission profile, a new `AgentAdapter` field. It is the agent's own mode for running
     without dialogs inside the project:
     - claude: `--permission-mode auto`, which keeps claude's own classifier under the rails
     - codex: an approval policy of `on-request` with `approvals_reviewer = auto_review` (codex
       0.147.0 and newer), and no sandbox of ours. `never` cannot escalate, so `npm install`, `git
       push`, `gh` and the `flightdeck` CLI would fail instead of being reviewed, and an explicit
       sandbox makes Flight Deck drop the control-socket grant. `auto_review` is codex's own
       reviewer, the counterpart of claude's `auto` classifier.
     - the others: whatever their adapter measures as the equivalent

     A dialog that still appears is answered by `promptResponder` and `dialogDriver` under the
     guide's policy: allow work inside the project and the vault verbs, and deny anything the rails
     forbid, with the reason. `scripts/test-adapters.sh` gains a probe per agent that the profile
     leaves no dialog unanswered.

     *As built, 2026-12-15 (R16, R17, R22, R31).* Flight Deck answers only the dialogs of grok, agy and
     OpenCode, which have no mode that runs without dialogs. A dialog from claude's `auto` or
     codex's `auto_review` is one the agent's own reviewer chose to put to a person, and approving it
     here would overrule that reviewer, so it is the person's. The policy is not "allow all but what
     the rails forbid". It denies what a deny rule matches, with the reason; it approves a file inside
     the project or a public web page; and it leaves everything else to the person. **That is every
     shell command, `fd-guide`'s included (R31):** an agent that can edit the project decides what
     even `git status` runs there. So guided grok, Gemini and OpenCode tabs ask often, and claude or
     codex is recommended for a person who is not an engineer. The vault verbs wait for Plan 2. The
     per-agent "no dialog is left unanswered" probe was not built; the hook rows of `scripts/adapterprobe/hookprobe.py` are the only per-agent probes.
  3. **The new-project default.** A guided project's "new session" opens a tab on the guide's
     `start` skill, with the project's agent: the first-run default, or whatever the project assigns.
  4. **Swarm workers.** Workers in a guided project may be any agent. They get the guide pack's rails
     (§9) and the vault environment (§10), but not the ask-gate (§6). A stuck worker keeps the
     existing route: its `BLOCKED:` becomes a Need, and its slot goes to the next ready task.
- **Where the project lives.** "New product" in guided mode creates the project folder under
  `~/Products/<name>` (the location can be changed in Settings) and registers it as a Flight Deck
  project first. The `guide-start` tab then opens in that folder, and bootstrap creates the repo in
  place. The conversation and the project are never in different folders. *(Designer's call.)*
  *(As built, 2026-12-15, R35: "No" and "A little" open `~/Products/First product`. The home folder is never a
  project, and `guide-start` gives each later product a folder of its own. No "New product" button and no
  setting for the location yet.)*
- **First-run setup.** After "No", the first tab runs `guide-setup`. It installs what the catalog
  needs, using Homebrew:
  - git, gh, node, uv and br
  - the Chrome extension check
  - the chosen agent's login, and a claude login for the `/chrome` helper

  The agent does every step it can.
- **Getting Homebrew onto a Mac that has none.** A non-developer's Mac usually has no Homebrew. Setup
  tries these in order and stops at the first that works:
  1. **Already installed.** It uses the existing install.
  2. **The official installer package.** It downloads Homebrew's own `.pkg` from its GitHub
     releases, and checks the package signature with `pkgutil --check-signature` against Homebrew's
     Developer ID before it trusts the file. It installs through one native macOS password dialog,
     an `osascript` `do shell script "installer -pkg …" with administrator privileges`, so the person
     types their password once and clicks through no installer screens. When that dialog cannot be
     used, it opens the package in macOS Installer instead, the GUI route, and the person clicks
     through it.
  3. **The fallback: Terminal with the command ready.** It opens the default Terminal app with
     Homebrew's official install command already running, so the person only types their password.
     When it cannot run the command there, it puts the command on the clipboard and shows it in the
     Need with "paste this into Terminal and press Return".

  Each route that needs the person is one `handoff` Need, batched with any others: the password, the
  Installer click-through, or the paste.
  - **The Command Line Tools.** Homebrew needs Apple's Command Line Tools. When they are missing and
    the package route does not install them, `xcode-select --install` opens Apple's own dialog. Its
    one click goes in the same handoff batch.
  - **Tools that skip Homebrew.** Where Flight Deck already pins a tool as a managed copy
    (`ToolResolver`/`ToolPins`, as it does for tofu), setup uses that copy and does not install it
    through Homebrew.

  *(Designer's call: the order of the routes. The builder confirms which of these the current
  Homebrew package does, including whether it installs the Command Line Tools itself.)*

### 2. The guide skill pack

The skills live in `Resources/GuidePlugin/skills/`. Each one is invoked by the agent, not typed by the person.

| Skill | Does |
|---|---|
| `guide-start` | The intake conversation. It asks what the product is for and who uses it, in the person's words. It maps that to a catalog stack and writes the direction brief (§5). It is the only place open questions are allowed. |
| `guide-setup` | Machine prerequisites (above). It is idempotent, and every other skill reruns it as a check. |
| `guide-bootstrap` | Creates the repo from the stack's template, the GitHub remote, CI, branch protection, environments and the first deploy (§4). |
| `guide-accounts` | The `/chrome` concierge. It signs up for each service the stack needs, picks plans, fetches keys into the vault and wires them up (§7). |
| `guide-ship` | The everyday loop for any change: branch, build, test, rails review, PR, merge, deploy, verify, then a plain-language update (§8). It sends feature-sized work to Flight Control. |
| `guide-rails` | Architecture and security checks: the per-change review, the weekly sweep, and the drift report (§9). |
| `guide-explain` | Explains anything the person asks about: what a decision means, what broke, what something costs. It is read-only. |

`guide-start` decides when a stack fits. When no catalog entry fits, it says so plainly in the brief
and offers the closest stack, or none. It never improvises an uncatalogued stack in guided mode.

### 2a. The tools

A skill decides *what* to do and talks to the person. A tool does the steps that must come out the
same every time, and reports the result as JSON so the skill can resume after a failure. Each skill
calls its tools rather than writing the steps out as shell commands for the model to retype.

**Where the tools live and what they are written in.** *(Designer's call.)*
- **`fd-guide`** is one Swift executable with subcommands, embedded at `Contents/MacOS/fd-guide`
  beside `flightdeck` and `fdindex` (`project.yml`'s `destination: executables` pattern). It is
  compiled, not a script. A non-engineer's Mac may have no Python: `/usr/bin/python3` is a stub that
  asks the person to install the Command Line Tools. That is an interruption, and a broken first run.
- **`flightdeck secret` and `flightdeck need`** are verbs of the existing `flightdeck` binary, not
  `fd-guide`, for two reasons. `need` needs the running app, which owns the Needs badge and
  notifications. `secret` must run as the binary that is signed with Flight Deck's identity, so the
  Keychain item ACL trusts it (§10).
- **Hooks** are `fd-guide hook <name>` subcommands. The guide pack's agent-neutral hooks manifest
  names them, and each adapter's `guideInstaller` translates the manifest into that agent's own format
  (§1). They are not separate scripts. `fd-guide hook` reads each agent's hook payload and writes each
  agent's reply format, so one hook rule serves every agent.
- **Thin zsh wrappers** go in `Resources/GuidePlugin/bin/`, only where a plugin file must point at a
  path. Every wrapper execs `fd-guide` and finds it the way `Resources/RouteShim/` finds this build's
  CLI: `FLIGHTDECK_CLI` or its own bundle, before it trusts `PATH`.
- **Guided tabs get `fd-guide` on `PATH`** through the same per-tab launch environment that
  `DelegationBootstrap` builds for route shims.

**The tools.** Every subcommand is idempotent and prints JSON.

| Tool | Paired skill | Does |
|---|---|---|
| `fd-guide doctor [--fix]` | `guide-setup` | Checks the prerequisites (git, gh, node, uv, br, Chrome and its extension, claude login and plan). `--fix` installs Homebrew first by the route order in §1 when it is missing, then installs through it, and reports each step that needs a person (the macOS password, the Installer click-through, the pasted Terminal command, the Command Line Tools dialog, the extension install) as a `handoff` item for the skill to raise as a Need. |
| `fd-guide catalog ls\|show STACK\|validate` | `guide-start`, `guide-bootstrap` | Reads `Resources/Guide/catalog`. `show` prints a stack's services, its secrets with where each goes, its cost model and its when-to-pick rules. `validate` is also the catalog's test entry. |
| `fd-guide new STACK DIR --name N` | `guide-bootstrap` | Renders `template/` into `DIR`, with substitutions, `git init` and `br init`. |
| `fd-guide bootstrap DIR [--step S]` | `guide-bootstrap` | Runs the steps in §4 in order: `gh repo create`, branch protection through `gh api` once Pro is met, environments, the first deploy. It records each step's state in `.guide/bootstrap.json`, so a rerun resumes at the first step not done. |
| `fd-guide check [--ci]` | `guide-ship`, `guide-rails` | Runs the stack's `checks.toml`: gitleaks, osv-scanner, semgrep, boundary lint, and the stack's own checks such as RLS coverage. It returns structured findings. CI runs the same command with `--ci`, so a local pass and a CI pass mean the same thing. The checkers are fetched and pinned by SHA-256, the way `ToolResolver`/`ToolPins` pin tofu. |
| `fd-guide probe key SERVICE NAME` · `probe deploy` · `rollback` | `guide-accounts`, `guide-ship` | Runs a key's verification probe from `service.toml` (the value goes in through the vault, never on argv). Runs the stack's health probe after a deploy, and rolls back to the previous build. |
| `fd-guide decide --what … --why … --undo …` | every skill | Appends one entry to `.guide/decisions.md` in a fixed format that `guide-explain` and the sweep parse. |
| `fd-guide brief show\|status` | the gate, `guide-start` | Reports whether `.guide/direction.md` is confirmed, and prints it. |
| `fd-guide hook ask-gate\|stop-gate\|rails` | every agent's hooks | The question gate, the end-of-turn gate ported from `stop-gate.py` into Swift (§6), and the rails deny list (§9). It is one implementation, with a reader and writer for each agent's hook payload. |
| `fd-guide gate judge` | Flight Deck's own gate | Reads a turn's final message, and reports whether it ends on a question, an offer or a step handed back. This is the same rule as `stop-gate`. Flight Deck's own gate calls it (§6). |
| `git` shim | every agent | A per-tab `PATH` shim, built like the route shims (`DelegationBootstrap`, `Resources/RouteShim/`). In a guided project it refuses skipped hooks, force-pushes, and direct pushes to `main`, then runs the real `git`. |
| `flightdeck secret …` | `guide-accounts`, templates | The vault (§10). |
| `flightdeck need …` | every skill | Raises and lists Needs from a normal tab (§6). |

The skills themselves stay short. Each one says when to call which tool, how to read the tool's JSON,
and what to tell the person.

### 3. The catalog

The catalog is bundled at `Resources/Guide/catalog/<stack>/`, as a folder reference like
`Resources/Infra/presets/`. Each entry holds:

- `stack.toml`: its name, a one-line pitch and when-to-pick rules for `guide-start`, the services it
  needs (with references to `Resources/Guide/services/<service>/`), the secrets it needs by name and
  where each goes, its CI workflow, its deploy targets and its cost model (free-tier limits, then the
  first paid step).
- `template/`: the starter repo. It contains the code skeleton, `AGENTS.md`/`CLAUDE.md` with the
  architecture rules, `ARCHITECTURE.md` in plain language, `.github/workflows/`, the lint and boundary
  config, the gitleaks config, and `.guide/` (§5).
- `checks.toml`: the stack's checks (§9).

The five first entries are below. The provider picks are *designer's calls*, chosen for free tiers,
CLI and API coverage, and sign-in with GitHub:

| Stack | Default build | Services |
|---|---|---|
| Web app | TypeScript, Next.js, Supabase (Postgres, auth, storage) | GitHub, Vercel, Supabase |
| Static / marketing site | Astro, with optional forms | GitHub, Cloudflare (Pages, and DNS if they have a domain) |
| Mobile app | Expo / React Native, EAS Build and Submit, with a Supabase backend when needed | GitHub, Expo, Supabase, Apple Developer (99 USD/yr, ID check), Google Play (25 USD once, ID check) |
| Automation / scripts | Python (uv), jobs as GitHub Actions cron | GitHub, plus whichever SaaS APIs the job connects |
| Data (Python) | Python (uv), Polars and DuckDB locally, managed Postgres for shared data, Marimo or Streamlit dashboards, heavy jobs on Flight Deck cloud infra hosts | GitHub, Supabase or Neon, AWS or GCP (through `flightdeck infra`) |

Shared services are defined once in `Resources/Guide/services/<service>/`. Each has a `service.toml`
(sign-up URL, preferred sign-in, plans, the keys to fetch, where to place each key, a verification
probe per key) and `flow.md`, browser guidance for the concierge. The guidance names landmarks, not
selectors, because dashboards change their UI. Each flow records the date it was last verified.

### 4. Bootstrap

Bootstrap runs `guide-bootstrap` once the brief is confirmed. The agent does all of it:

1. Create the local repo from `template/` and run `br init`. The Needs and Flight Control features need
   beads.
2. Create the GitHub repo with `gh repo create`, private by default. The GitHub account comes from
   accounts (§7) if the person has none.
3. Raise the GitHub Pro `spend` Need, unless the account already has Pro. When it is met, enable
   branch protection on `main`: PR required, CI checks required, no force push, linear history. No
   human review is required, because the rails review is the reviewer (§9). Until then, enforcement
   is local only: the rails hooks deny direct pushes to `main` and merges past a failing check, and
   `guide-ship` merges only after every required check is green. The weekly sweep reports once on
   which kind of enforcement is in force. *(Designer's call: how it behaves before approval.)*
4. Set up environments: preview, one per PR where the host supports it (Vercel, Cloudflare Pages, EAS
   channels), and production on merge to `main`.
5. Create the first deploy, an empty but real product at a real URL, and verify it with the stack's
   health probe.
6. Register the project in Flight Deck with guided mode on, and Flight Control on so feature-sized work
   can become intakes.

### 5. The direction brief and the decision log

- **The direction brief.** `.guide/direction.md` is committed. It holds:
  - what the product is and who it is for, in the person's words
  - the chosen stack and why
  - what is in scope now, and what is explicitly later or out
  - the cost posture: free tiers while building, paid upgrades raised as one `spend` Need at the
    go-live milestone, a monthly ceiling for metered costs, and every other new recurring cost raised
    as its own `spend` Need
  - anything they said they care about (look, tone, platforms)

  The person confirms it once, through the agent's own plan approval where it has one (claude's
  `ExitPlanMode`), and otherwise through one confirm card that Flight Deck shows for
  `fd-guide brief show`. That confirmation is the "confirmed direction" the gate keys on.
- **The decision log.** `.guide/decisions.md` is committed and append-only. Every choice the agent
  makes instead of asking goes here: what it chose, the alternatives in a line, why, and how to change
  it ("say: use Postgres arrays instead"). `guide-explain` reads it.
- **Changing direction.** When the person asks for something outside the brief, such as a new
  platform, payments, or a different audience, `guide-start` amends the brief, and the person confirms
  the amendment the same way. Inside the brief, the agent never asks.

### 6. The ask-gate (never prompt for what an agent can do)

There are three sources of interruption. All three are gated once `.guide/direction.md` is confirmed.

1. **Questions the agent asks.** The gate has two layers, so every agent is covered.
   - **Native hooks, where the agent has them.** A hook before the tool runs denies the agent's
     question tool. That tool is `AskUserQuestion` in claude, and whatever each adapter names in the
     others. It is denied unless it comes from `guide-start` amending the brief, and the deny tells
     the agent to decide, log the decision with `fd-guide decide`, and continue. An end-of-turn hook
     (`fd-guide hook stop-gate`, ported from `stop-gate.py`) blocks a turn that ends on a question, an
     offer, or a step handed back that the agent could run. It also blocks a turn that ends "please go
     to … and click …", unless the same turn raised a Need for that step.
   - **Flight Deck's own gate, for every agent.** This layer needs no hooks. When a guided tab's turn
     ends, Flight Deck reads the final message (the same transcript that the timeline and
     `AgentOutputScan` read) through `fd-guide gate judge`. When the judge fails the turn, Flight Deck
     sends the agent a follow-up turn through `textChannel`: decide it, log it, carry on. A native
     question dialog the agent opens anyway is answered through `promptResponder`/`dialogDriver`
     with the same instruction. The person sees the follow-up as a dimmed system line, not as a
     question. On an agent whose native hooks cover the case, this layer finds nothing to do.
     *(Designer's call: this layer is what makes the rule independent of the agent, and it is built
     first.)*

   *As built, 2026-12-15.* The turn judge runs inside Flight Deck (`GuideGate` calls `TurnJudge`
   directly), not through the `fd-guide gate judge` process, which stays as a command. A person's
   message gets one redirect, and a question dialog is dismissed with that message as the reason. The
   follow-up opens with `GuideGate.followUpPrefix`, but the timeline and the phone do not yet dim it
   (FOLLOWUPS, "Guided mode foundation").
2. **Permission dialogs.** See the permission profile per agent and `promptResponder` (§1), and its
   "As built" note: only grok, agy and OpenCode dialogs are answered, and never one about a
   shell command (R16, R22, R31).
3. **Things only a human can do.** These go to the Needs queue. They are never asked in chat.

**Need kinds.** The guide uses the existing kinds `credential`, `access`, `approval` and `signoff`,
and adds two:

- `handoff`: a step that only a human can do at a keyboard. Examples are a CAPTCHA, a 2FA code, card
  entry, accepting terms of service, an ID or selfie check, the macOS password, and "check your phone".
  The `fd-need` block carries `where`, which is the Chrome tab or app the step is in, and plain
  instructions. A probe, when one exists, is the agent re-reading the page or running the CLI check.
- `spend`: a new recurring or one-time cost. It carries the service, the amount, how often it recurs,
  and what you get for it, and it names the free alternative it already checked. Marking it met is the
  person's approval. A declined spend Need sends the agent back to the free path, and the decision is
  logged. A spend Need takes one of three shapes:
  - `item`: one subscription or fee, such as GitHub Pro or the Apple Developer Program.
  - `launch`: the go-live bundle of paid upgrades, listed line by line. It is approved as a whole.
  - `ceiling`: a monthly ceiling for metered costs. Meeting it writes the project's `BudgetSettings`.
    `flightdeck infra` and the usage-billed API wiring spend against the ceiling without asking, and
    crossing it raises a new `ceiling` Need.

*(Designer's call: two new kinds, rather than overloading `approval`, so the queue can group them
and the phone can show the money in a `spend` Need.)*

**A fourth source: the Chrome extension.** Claude in Chrome has its own confirmations and
refusals, for example on account creation, password entry, sharing personal data and purchases, plus
the site permissions in its own UI. The ask-gate and `promptResponder` cannot answer these. Phase 4
therefore **starts with a feasibility probe** on one real sign-up flow, run with a throwaway identity
and with the maintainer present. The probe records which confirmations fire on the claude version
Flight Deck pins. The plan is as follows. *(Designer's call.)*
- `guide-setup` grants the extension's site permissions for every service domain in the catalog, up
  front, as one `handoff` Need.
- A confirmation that still fires during a sign-up becomes part of that service's batched `handoff`
  Need, never one Need per confirmation.
- A service whose flow the extension refuses outright is marked in its `service.toml` as
  `concierge = "assisted"`. The agent then prepares everything: the page is open and the choices are
  written down. The person does the clicks during the batched handoff, and the agent takes over
  again at key fetch.

**Batching.** The agent raises a Need the moment it knows one is coming. It does not raise it when it
hits the wall, and it keeps doing every other piece of work. The person is notified (a badge, then a
notification) only in two cases:

- the agent has nothing left that it can do
- a `handoff` Need will expire, such as a 2FA code or a sign-up session with a time limit

For the second case the concierge front-loads the work: it opens every sign-up and leaves every
expiring step in place, so the person can clear them in one sitting. *(Designer's call.)*

**`flightdeck need`.** This is a new verb group, so a normal tab can raise Needs without a swarm:
`need raise --kind K --title T [--where W] [--probe …] [--blocks BEAD…]`, `need ls`, `need wait ID`,
and `need cancel ID`. It writes the same deferred need bead as planning does. The Needs badge moves
from the swarm header to the project row too, so a guided project shows Needs with no swarm running.
The phone's existing Needs support covers the rest. The builder checks what the phone shows for a
need raised outside an intake.

### 7. The accounts concierge (`/chrome`)

The concierge runs `guide-accounts`, per service the stack names, in Chrome via claude's `/chrome`.

**It works from any guide tab.** When the guide tab already runs claude, it does the browser work
itself. With any other agent, the guide tab opens a claude **helper tab** in the same project
(`flightdeck new` with claude), and hands it one service at a time through the orchestrate verbs
(`send --wait`). Results come back as files: `.guide/accounts.md`, vault entries and Needs. Keys
never cross through the conversation. The helper tab runs the same guide pack, and it closes when
the run is done. With no claude account at all, every service runs as `concierge = "assisted"`
(§6). *(Designer's call.)*

0. **Prerequisite.** The feasibility probe and the extension setup in §6 come first.
1. **Sign in.** It prefers sign-in with GitHub (created first) or Google, to keep passwords few. Where
   a password is unavoidable, the agent generates it and stores it in the vault (§10).
2. **Make choices.** The agent picks plan, region, project name and every other option itself, by the
   service's `service.toml` and the brief, and logs each choice. A choice that costs money becomes a
   `spend` Need. While building, the free tier is always the default (decision 7).
3. **Handle the steps a human must do.** CAPTCHA, 2FA, card entry, ToS acceptance and ID checks each
   become one `handoff` Need, front-loaded as in §6. The agent never types or reads a card number.
4. **Verify the email itself.** The person is signed in to their mail in the same Chrome, so the agent
   opens only the verification message from the service it just signed up for, and follows its link.
   *(Designer's call: this is agent-doable, so asking would break the rule. It is limited to that one
   sender and that one message, and it is logged.)*
5. **Fetch the keys.** It reads each key from the dashboard into `flightdeck secret set`, which reads
   stdin and never echoes. It then wires the key into GitHub Actions secrets, the hosting provider's
   environment, and the vault entries for local dev and swarm agents, and runs the key's verification
   probe.

Each run leaves a record in `.guide/accounts.md`: service, account identity, plan, what was
connected, and the date. It holds no secrets.

### 8. The development process (`guide-ship`)

Every change, however small, follows the same path:

1. A branch.
2. The agent builds it, with tests that it writes.
3. Local checks: lint, typecheck, tests, and the stack's rails checks.
4. The rails review (§9).
5. A PR, with a plain-language description.
6. CI goes green.
7. Merge. A preview link appears on the PR along the way.
8. The production deploy.
9. A health probe after the deploy. When it fails, the agent rolls back by itself (redeploy the
   previous build, or revert the merge) and logs it.
10. A two- or three-line plain-language update in the tab: what changed, where to see it, and what it
    cost if anything.

**Go-live.** The brief names what "ready for real users" means. When the product meets it, or when
the person says to launch, `guide-ship` raises the `launch` spend Need (decision 7). Production keeps
deploying on the free tiers in the meantime, as a preview of the real thing. When the launch Need is
met, the agent applies the upgrades and logs them. *(Designer's call: the trigger.)*

**Feature-sized work** is anything the agent judges to need more than one session of work, or parallel
tasks. The agent creates a Flight Control intake with `flightdeck intake create`, chooses the fidelity
itself, answers the intake's clarifying questions from the brief and the decision log, and reviews and
releases the change set itself. In a guided project the change-set review is agent work, not a prompt,
so it starts the swarm. Clarifying questions the brief cannot answer are a brief amendment (§5),
asked once by `guide-start`. Needs that the intake planning finds land in the same queue.

### 9. Rails (architecture and security)

There are four layers. Each stack's `checks.toml` fills in the specifics.

1. **In the template.** Architecture rules sit in `AGENTS.md`/`CLAUDE.md`, and each stack enforces
   boundaries by lint, for example eslint boundaries for TS and import-linter for Python, so a rule
   is a failing check and not a request. Secure defaults are in the template from the start. For
   example:
   - Supabase row-level security is on for every table, with a check that fails on any table without a
     policy.
   - The service-role key never reaches a client bundle.
   - Every API route has auth unless it is listed as public.
   - Inputs are validated at the boundary.
2. **In CI.** CI runs:
   - gitleaks (secrets)
   - osv-scanner or the ecosystem audit (dependencies)
   - semgrep with the stack's rule set (SAST)
   - a license allowlist
   - the stack's own rails checks

   Required checks are pinned by branch protection.
3. **In the agent.** There are two sub-layers, so every agent is covered.
   - **Agent-neutral.** The `git` shim and git hooks (`pre-commit` and `pre-push` run
     `fd-guide check`) work the same under every agent. Server-side branch protection (§4) catches
     whatever gets past them.
   - **Native.** Where an agent can block a tool call before it runs, `fd-guide hook rails` denies the
     list below. Where it cannot, the agent-neutral layers and CI are the enforcement, and the weekly
     sweep reports which agents had native rails.

   The deny list covers any action that disarms the rails:
   - editing or deleting a required workflow or rails config without a logged reason
   - `--no-verify` and force-push
   - disabling RLS, or widening a public bucket or policy
   - committing `.env*` or a vault value
   - reading `~/.ssh`, the keychain directly, or other projects
   - `curl | sh` from unlisted hosts

   A denial tells the agent the safe way. *(Designer's call: a rails change is allowed, but only with
   a logged reason that the weekly sweep re-checks.)*
4. **Review.** Before every merge, a second agent runs a rails review against the stack's rules and the
   diff, using the `code-review` skill with the rails as its rubric. Blocking findings get fixed before
   the PR opens. Once a week, or after every tenth merge, the `guide-rails` sweep reads the whole repo
   for architecture drift, stale dependencies, rails changes and their reasons, and the cost run-rate.
   It writes a short plain-language report into the tab. It raises a `signoff` Need only for a
   finding the agent cannot fix by itself.

### 10. The vault

The vault is `flightdeck secret`, Keychain service `dev.flightdeck.vault`, with items namespaced by
project and name.

- **The verbs:**
  - `secret set NAME [--project P]`: the value comes from stdin and is never echoed.
  - `secret ls`: names, dates and where each is wired, never values.
  - `secret exec [--project P] -- CMD`: runs CMD with the project's secrets in its environment.
  - `secret sync github|vercel|cloudflare|supabase|eas [--project P]`: pushes the secrets to that
    platform's secret store through its CLI.
  - `secret rm NAME`.

  There is no `get` that prints. *(Designer's call.)*
- **Local dev.** Templates run dev servers and scripts through `flightdeck secret exec`, so no `.env`
  file is written.
- **Swarm agents and guide tabs of any agent.** A guided project's vault entries are merged into the
  launch environment of every agent's tab and worker, through each adapter's environment path. For
  claude that is beside the leased account's `settings.json` `env`; for the others it is
  `environment(for:)` and `launchEnvironment`. Need probes of form `{"env": …}`
  check the vault too.
- **Redaction.** Vault values join `SecretRedaction`'s patterns as exact matches for everything
  Flight Deck itself renders or forwards: the phone, the timeline pager, need probe output and infra
  output. A claude transcript cannot be redacted after the fact. A key the concierge reads from a
  dashboard is in that model context once. This is accepted and documented.
- **Keychain access.** The access prompt is a `handoff` the first time, and the item ACL trusts the
  Flight Deck signature after that. This is the same pattern and the same caveats as
  `dev.flightdeck.host`.

## What is left to the builder

- **The phases and their order.** A suggested order:
  1. guided-mode plumbing and the ask-gate
  2. the vault and `flightdeck need`
  3. one stack end to end (the web app)
  4. accounts for that stack's services, starting with the `/chrome` feasibility probe (§6)
  5. the remaining stacks
  6. the rails sweep
- How `guide-setup` detects the Claude plan.
- Each agent's question tool, hook events and dialog-free permission mode, measured by
  `test-adapters.sh`, and how `guideInstaller` maps the hooks manifest onto each agent.
- The internal layout of `fd-guide`: one Swift target with subcommand files, and whether any pure
  logic is shared with IntakeKit, for example the `fd-need` block encoder.
- How `promptResponder`'s guided policy is expressed.
- The exact `fd-need` fields for `handoff` and `spend`, and how the phone renders them.
- The redaction match strategy for vault values.
- How "feature-sized" is judged, beyond the rule in §8.
- A drift check for service `flow.md` guidance. Like `test-adapters.sh`, it should be cheap by default
  and never create a real account unasked.
