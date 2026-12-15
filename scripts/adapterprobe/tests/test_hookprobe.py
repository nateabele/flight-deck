# scripts/adapterprobe/tests/test_hookprobe.py
#
# `hookprobe.py` without any agent: the hook it plants, the folder it confines an agent to, and how
# the two matrix rows read a report. No login is read and no model is called.
import json, os, subprocess, sys, tempfile, unittest
from unittest.mock import patch

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
import capabilities, hookprobe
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

    def test_agy_is_answered_in_both_formats(self):
        p = self.probe("gemini")
        self.assertIn("hookSpecificOutput", self.fire(p, "pre", {"toolCall": {"name": "run_command"}}))
        self.assertEqual(self.fire(p, "pre", {"toolCall": {"name": "ask_question"}})["decision"], "deny")
        self.assertEqual(self.fire(p, "stop", {"continuationActive": False})["decision"], "continue")
        self.assertEqual(p.report()["preToolUse"]["tools"], ["run_command", "ask_question"])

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

    def report(self, refused=True, flags=(False, True), messages=("a", "b"), fired=True, **notes):
        return {"notes": notes, "preToolUse": {"fired": fired, "shellRefused": refused},
                "stop": {"fired": fired, "continued": len(flags) > 1, "flags": list(flags), "messages": list(messages)}}

    def test_the_cheap_tier_never_runs_them(self):
        tiers = {r.key: r.tier for r in ROWS if r.key.startswith("hooks.")}
        self.assertEqual(tiers, {"hooks.pretooluse.deny": "full", "hooks.stop.block": "full"})

    def test_a_tool_that_ran_anyway_is_broken(self):
        self.assertEqual(self.cell("hooks.pretooluse.deny", "codex", self.report()), "ok")
        self.assertEqual(self.cell("hooks.pretooluse.deny", "codex", self.report(refused=False)), "broken")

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
