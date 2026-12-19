# scripts/adapterprobe/tests/test_hookprobe.py
#
# `hookprobe.py` without any agent: the hook it plants, the folder it confines an agent to, and how
# the two matrix rows read a report. No login is read and no model is called.
import json, os, subprocess, sys, tempfile, time, unittest
from unittest.mock import patch

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
import capabilities, hookprobe, run
from capabilities import ROWS, verdict


class HookTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)

    def probe(self, agent):
        return hookprobe.Probe(agent, self.temp.name)

    def fire(self, probe, event, payload):
        out = subprocess.run(["/bin/sh", "-c", probe.command(event)], input=json.dumps(payload),
                             capture_output=True, text=True, check=True).stdout
        return json.loads(out) if out else None

    def test_it_denies_a_tool_and_blocks_only_the_first_stop(self):
        p = self.probe("codex")
        denied = self.fire(p, "pre", {"tool_name": "request_user_input"})
        self.assertEqual(denied["hookSpecificOutput"]["permissionDecision"], "deny")
        self.assertEqual(self.fire(p, "stop", {"stop_hook_active": False, "last_assistant_message": "a"})["decision"], "block")
        self.assertIsNone(self.fire(p, "stop", {"stop_hook_active": True, "last_assistant_message": "b"}))
        report = p.report()
        self.assertTrue(report["preToolUse"]["questionRefused"])
        self.assertEqual(report["stop"]["flags"], [False, True])
        self.assertEqual(report["stop"]["messages"], ["a", "b"])
        self.assertTrue(capabilities._hook_blocks_a_stop_once(report))

    def test_groks_stop_at_session_end_is_not_a_turn_end(self):
        p = self.probe("grok")
        self.assertIsNone(self.fire(p, "stop", {"reason": "shutdown", "stopHookActive": False}))
        self.assertFalse(p.report()["stop"]["fired"])

    def test_agy_is_answered_in_its_own_format(self):
        p = self.probe("gemini")
        for tool in ("run_command", "ask_question"):
            self.assertEqual(self.fire(p, "pre", {"toolCall": {"name": tool}})["decision"], "deny")
        self.assertEqual(self.fire(p, "stop", {"continuationActive": False})["decision"], "continue")
        self.assertEqual(p.report()["preToolUse"]["tools"], ["run_command", "ask_question"])

    def test_claude_may_look_its_question_tool_up(self):
        # The tool is loaded by name first. Refused there, the turn never gets to ask.
        p = self.probe("claude")
        self.assertIsNone(self.fire(p, "pre", {"tool_name": "ToolSearch"}))
        self.assertIsNotNone(self.fire(p, "pre", {"tool_name": "AskUserQuestion"}))

    def test_a_shell_that_was_never_called_was_not_refused(self):
        for agent, shell in (("codex", "Bash"), ("grok", "run_terminal_command")):
            with tempfile.TemporaryDirectory() as root:
                p = hookprobe.Probe(agent, root)
                self.fire(p, "pre", {"tool_name": hookprobe.QUESTION_TOOLS[agent][0]})
                self.assertFalse(p.report()["preToolUse"]["shellSeen"])
                self.assertFalse(p.report()["preToolUse"]["shellRefused"])
                self.fire(p, "pre", {"tool_name": shell})
                self.assertTrue(p.report()["preToolUse"]["shellRefused"])

    def test_every_wait_ends_before_the_row_is_given_up_on(self):
        self.assertLess(hookprobe.BUDGET + 30, run.ROW_TIMEOUT["full"], "30 s to stop the agent and report")
        p = self.probe("codex")
        p.deadline = time.time() + 1
        silent = subprocess.Popen(["/bin/sleep", "30"], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        self.addCleanup(silent.communicate)
        self.addCleanup(silent.kill)
        started = time.time()
        with self.assertRaises(RuntimeError):
            hookprobe.AppServer(silent, p).request("initialize", {})
        self.assertLess(time.time() - started, 5)
        self.assertLessEqual(p.left(180), 1)

    def test_nothing_outside_the_scratch_folder_can_be_written(self):
        p = self.probe("claude")
        with tempfile.TemporaryDirectory() as outside:
            script = f"echo in > in; echo out > '{outside}/out'"
            p.spawn(["/bin/sh", "-c", script], hookprobe.environment(p.root), stderr=subprocess.DEVNULL).wait(20)
            self.assertEqual(os.listdir(outside), [])
        self.assertTrue(os.path.exists(os.path.join(p.project, "in")))

    def test_no_refresh_token_is_copied_and_no_tab_variable_is_passed_on(self):
        login = {"tokens": {"access_token": "a", "refresh_token": "r"}, "x": {"refreshToken": "r"}}
        self.assertNotIn('"r"', json.dumps(hookprobe.without_refresh(login)))
        with patch.dict(os.environ, {"FLIGHT_DECK_SESSION_ID": "x", "CLAUDECODE": "1"}):
            e = hookprobe.environment("/scratch")
        self.assertEqual(e["HOME"], "/scratch/home")
        self.assertFalse([k for k in e if k.startswith(("FLIGHT", "CLAUDE"))])


class RowTests(unittest.TestCase):
    """What each outcome reads as in the matrix."""

    class Context:
        pass

    def cell(self, key, agent, report):
        row = next(r for r in ROWS if r.key == key)
        with patch.object(hookprobe, "probe", return_value=report) as probe:
            ctx = self.Context()
            o = row.run(ctx, agent)
            row.run(ctx, agent)
        self.assertEqual(probe.call_count, 1, "a second row must not spend a second turn")
        return verdict(o.declared, o.observed, o.absent_reason_holds)

    def report(self, refused=True, flags=(False, True), messages=("a", "b"), fired=True, shell=True,
               question=True, question_refused=True, **notes):
        return {"notes": notes, "preToolUse": {"fired": fired, "shellSeen": shell, "shellRefused": shell and refused,
                                               "questionSeen": question, "questionRefused": question and question_refused},
                "stop": {"fired": fired, "continued": len(flags) > 1, "flags": list(flags), "messages": list(messages)}}

    def test_the_cheap_tier_never_runs_them(self):
        tiers = {r.key: r.tier for r in ROWS if r.key.startswith("hooks.")}
        self.assertEqual(tiers, {"hooks.pretooluse.deny": "full", "hooks.stop.block": "full"})

    def test_a_tool_that_ran_anyway_is_broken(self):
        self.assertEqual(self.cell("hooks.pretooluse.deny", "codex", self.report()), "ok")
        self.assertEqual(self.cell("hooks.pretooluse.deny", "codex", self.report(refused=False)), "broken")
        self.assertEqual(self.cell("hooks.pretooluse.deny", "codex", self.report(refused=False, question=False)), "broken")

    def test_a_question_that_reached_the_person_is_broken(self):
        self.assertEqual(self.cell("hooks.pretooluse.deny", "grok", self.report(question_refused=False)), "broken")

    def test_a_tool_the_turn_never_called_proves_nothing(self):
        for r in (self.report(shell=False), self.report(question=False)):
            self.assertEqual(self.cell("hooks.pretooluse.deny", "codex", r), "error")

    def test_a_turn_that_never_came_back_is_not_started_again(self):
        row = next(r for r in ROWS if r.key == "hooks.pretooluse.deny")
        ctx = self.Context()
        with patch.object(hookprobe, "probe", side_effect=SystemExit) as probe:
            with self.assertRaises(SystemExit):
                row.run(ctx, "codex")
            o = row.run(ctx, "codex")
        self.assertEqual(probe.call_count, 1)
        self.assertEqual(verdict(o.declared, o.observed, o.absent_reason_holds), "error")
        self.assertIn("did not finish", o.detail)

    def test_a_stop_without_the_flag_or_the_text_is_broken(self):
        self.assertEqual(self.cell("hooks.stop.block", "grok", self.report()), "ok")
        for r in (self.report(flags=()), self.report(flags=(False, False)), self.report(messages=()), self.report(flags=(False,))):
            self.assertEqual(self.cell("hooks.stop.block", "grok", r), "broken")

    def test_an_agent_that_could_not_be_asked_is_not_called_broken(self):
        self.assertEqual(self.cell("hooks.stop.block", "gemini", self.report(fired=False, accountRefused="x")), "needs-auth")
        self.assertEqual(self.cell("hooks.stop.block", "codex", self.report(fired=False, failure="x")), "error")

    def test_agy_hooks_that_start_to_work_are_reported(self):
        self.assertEqual(self.cell("hooks.pretooluse.deny", "gemini", self.report()), "rotted")
        self.assertEqual(self.cell("hooks.pretooluse.deny", "gemini", self.report(refused=False)), "by-design")


if __name__ == "__main__":
    unittest.main()
