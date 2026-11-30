# Human needs: end-to-end verification (2026-11-30)

Branch `feat/human-needs`, base `b94d00b0e`. Scope was reduced by controller ruling: Steps 1, 3 and 6
were run. Steps 2, 4 and 5 were not (see "Not run").

## Step 1: Gate (real `br`)

`Tests/FlightDeckTests/FlightControlL3/Needs/NeedsGateIntegrationTests.swift`,
`testTwoTasksSharingAnUnmetNeedAreGatedUntilItIsMarkedMet`. In a fresh temp git repo with `br init`:

1. A `ChangeSet` with one credential need (env probe `NEEDS_GATE_KEY`) and two tasks that depend on it
   is validated (`ChangeSetValidator`), planned (`ApplyPlanner.plan`) and applied by the real
   `BeadWriter` against the real `br` (`~/.local/bin/br`).
2. `br ready --json` lists neither task and not the need.
3. The post-release Mark met path runs: `NeedProbeRunner` with a passing env probe (real login shell),
   then `NeedBeadWriter.close(need, reason: "probe passed: <accounts>")`, the same reason format
   `IntakeService.markNeedMet` writes. `IntakeService.markNeedMet` itself needs a live intake and
   service, so it is not driven here; the probe and close it composes are.
4. `br ready --json` lists exactly the two tasks.

```
FD_TEST_LOCAL=1 FD_TEST_FILTER=NeedsGateIntegrationTests ./scripts/test-unit.sh
Test Case '-[FlightDeckTests.NeedsGateIntegrationTests testTwoTasksSharingAnUnmetNeedAreGatedUntilItIsMarkedMet]' passed (0.646 seconds).
Test Suite 'NeedsGateIntegrationTests' passed
	 Executed 2 tests, with 0 failures (0 unexpected) in 1.041 (1.042) seconds
```

Not skipped: `br` resolved, so the real binary ran.

## Step 3: Probe scope (real `SystemCommandRunner`, real login shell)

Same class, `testEnvProbeNamesOnlyTheAccountWithoutTheVariableAndNeverTheValue`. Two fake accounts,
`HasKey` (injected environment sets `NEEDS_E2E_KEY`) and `NoKey` (does not). The test first asserts the
variable is absent from the test process's own environment.

- `outcome.passed == false`
- `outcome.failingAccounts == ["NoKey"]`
- `outcome.results.map(\.account) == ["HasKey", "NoKey"]`
- the value does not appear anywhere in `"\(outcome)"`. The value used is `sekrit-value-7f3a`, not the
  one-letter `x`: a one-letter needle matches ordinary words ("exit", "Work") and would prove nothing.

Result: passed (0.395 s, same run as Step 1).

## Step 6: Full gate

### Logic lane

```
./scripts/test-logic.sh
** LOGIC TESTS PASSED: 2609 passed, 0 failed (log: DerivedData/fd-logic-test.log) **
```

### Unit gate

`./scripts/test-unit.sh` (remote lane) could not run:

```
UNIT FAIL: no UI-test host configured.
           cp scripts/local.env.example scripts/local.env and set FD_UITEST_HOST,
           or FD_TEST_LOCAL=1 to run on THIS Mac (it opens windows on this screen).
```

It ran locally instead: `FD_TEST_LOCAL=1 FD_SKIP_LOGIC=1 ./scripts/test-unit.sh` (the logic lane had
just passed above). 8970 test cases across all shards, both full runs.

Run 1 failed in 13 tests:

| Test | Verdict |
|---|---|
| `RouteShimShellTests` x5 | Pre-existing: fails identically at base `b94d00b0e` (5 tests, 9 assertion failures) |
| `ProjectViewInspectorLiveTests` x4 | Regression from this branch, fixed (below) |
| `CanvasAttachmentGuiTests` x1, `MermaidRenderTests` x1, `AgentProcessProbeTests` x1 | Flaky under the full sharded run: pass in isolation on the branch and at base |

The regression: the Needs mode is always offered (`DetailLayout.inspectorModes`), so the inspector's
segmented control is now `Notes / Rounds / Needs`, while the four live tests looked for exactly
`["Notes", "Rounds"]` with 2 segments. Fixed in
`Tests/FlightDeckTests/Intake/ProjectViewInspectorLiveTests.swift` (labels and `segmentCount == 3`);
`FD_TEST_FILTER=ProjectViewInspectorLiveTests` then ran 5 tests, 0 failures.

Base comparison: a temporary `git worktree add --detach <scratch>/base-wt b94d00b0e` ran
`RouteShimShellTests, CanvasAttachmentGuiTests, MermaidRenderTests, ProjectViewInspectorLiveTests,
AgentProcessProbeTests`: 25 tests, 9 failures, all in `RouteShimShellTests`. The worktree was removed.

Run 2 (after the fix) failed in 6 tests:

- `RouteShimShellTests` x5: pre-existing, as above.
- `NeedProbeRunnerTests.testTimeoutKillsTheWholeProcessGroup`: `XCTAssertLessThan failed: ("18.97") is not
  less than ("8.0")`. A wall-clock bound that tripped under whole-suite load. It passed in run 1 and
  `FD_TEST_FILTER=NeedProbeRunnerTests` passes 10 of 10 on its own. Flaky under load; not a logic failure.

No failure in run 2 is attributable to this branch's behaviour.

## Not run

Steps 2, 4 and 5 need this branch installed as `/Applications/Flight Deck.app`, which would replace the
app that this and other sessions are running in. Not run: requires installing the branch build over the
running app.

- **Step 2 (Replay):** would re-plan the fieldapp intake text behind fdq, srs, 1r1, lg6 and pi4 as a copy
  in a new intake, without touching fieldapp's beads, and check that the Needs queue holds every need in
  the spec's table before release: lg6 one need with Anthropic and OpenAI alternatives, 1r1 three separate
  needs, no two needs asking for the same input. The queue would be recorded.
- **Step 4 (Block):** would run a one-agent swarm on a scratch task whose prompt makes the agent emit
  `BLOCKED: need credential: X`, and confirm the slot is freed within one fill, the task is open behind a
  new need, and the next ready task is claimed.
- **Step 5 (Question):** would have the agent emit a plain `BLOCKED:` question and confirm the slot is
  kept and the blocker-card reply reaches the same session.
