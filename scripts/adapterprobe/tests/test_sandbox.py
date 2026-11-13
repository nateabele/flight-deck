import os, sys, tempfile, time, unittest
from unittest import mock
sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
from sandbox import AgentSandbox, UnsafeHome, guard_home, _CLAUDE_SESSION_MARKERS

HOME = os.path.expanduser("~")


class GuardTests(unittest.TestCase):
    def test_refuses_home_itself(self):
        with self.assertRaises(UnsafeHome):
            guard_home(HOME)

    def test_refuses_the_real_agent_homes(self):
        for p in (os.path.join(HOME, ".claude"), os.path.join(HOME, ".codex")):
            with self.assertRaises(UnsafeHome):
                guard_home(p)

    def test_refuses_anything_nested_under_home(self):
        with self.assertRaises(UnsafeHome):
            guard_home(os.path.join(HOME, "some", "deep", "path"))

    def test_refuses_a_symlink_that_points_into_home(self):
        with tempfile.TemporaryDirectory() as d:
            link = os.path.join(d, "innocent")
            os.symlink(os.path.join(HOME, ".codex"), link)
            with self.assertRaises(UnsafeHome):
                guard_home(link)

    def test_allows_a_temp_directory(self):
        with tempfile.TemporaryDirectory() as d:
            guard_home(d)  # must not raise

    def test_expands_tilde_before_resolving(self):
        # os.path.realpath alone does NOT expand `~` — only os.path.expanduser does. This does
        # not depend on cwd: expanduser resolves `~` from $HOME, not from the working directory.
        for p in ("~/.claude", "~/.codex"):
            with self.assertRaises(UnsafeHome):
                guard_home(p)


class SandboxTests(unittest.TestCase):
    def test_creates_both_homes_and_removes_the_tree(self):
        with AgentSandbox() as sb:
            root = sb.root
            self.assertTrue(os.path.isdir(sb.claude_home))
            self.assertTrue(os.path.isdir(sb.codex_home))
            # The property the sandbox exists to guarantee: nothing under the real home.
            self.assertFalse(
                os.path.realpath(root).startswith(os.path.realpath(HOME) + os.sep))
        self.assertFalse(os.path.exists(root))

    def test_env_names_the_sandbox_home_for_each_agent(self):
        with AgentSandbox() as sb:
            self.assertEqual(sb.env("claude")["CLAUDE_CONFIG_DIR"], sb.claude_home)
            self.assertEqual(sb.env("codex")["CODEX_HOME"], sb.codex_home)
            self.assertNotIn("CODEX_HOME", sb.env("claude"))

    def test_keep_retains_the_tree(self):
        sb = AgentSandbox(keep=True)
        with sb:
            root = sb.root
        self.assertTrue(os.path.exists(root))
        import shutil; shutil.rmtree(root)

    def test_a_failed_construction_never_leaves_a_partial_tree_behind(self):
        sb = AgentSandbox()
        with mock.patch.object(
            AgentSandbox, "_copy_credentials", side_effect=RuntimeError("boom")
        ):
            with self.assertRaises(RuntimeError):
                sb.__enter__()
        # Cleanup on a failed construction is unconditional — even with keep=True (not the case
        # here, but the property __enter__ must hold regardless).
        self.assertFalse(os.path.exists(sb.root))


class DaemonSweepTests(unittest.TestCase):
    """codex's TUI starts a `--managed-daemon` app-server under its `CODEX_HOME` that outlives
    the TUI. Removing the sandbox tree does not stop it, so 16 of them once piled up from old
    probe runs. Leaving the sandbox must stop every codex process with the sandbox's home, and
    nothing else: not a codex with another home, and not another program with this home."""

    def setUp(self):
        import subprocess
        self.bin = tempfile.mkdtemp(prefix="adapterprobe-bin-")
        self.procs = []
        # A stand-in compiled here, not a link to `/bin/sleep`: `ps -E` hides the environment
        # of Apple platform binaries, while the real codex (not one) shows it.
        src = os.path.join(self.bin, "nap.c")
        with open(src, "w") as f:
            f.write("#include <unistd.h>\nint main(void){sleep(60);return 0;}\n")
        self.codex = os.path.join(self.bin, "codex")
        self.not_codex = os.path.join(self.bin, "nap")
        for out in (self.codex, self.not_codex):
            r = subprocess.run(["cc", "-o", out, src], capture_output=True, timeout=60,
                               stdin=subprocess.DEVNULL)
            if r.returncode != 0:
                self.skipTest("no C compiler for the stand-in daemon")

    def tearDown(self):
        for p in self.procs:
            if p.poll() is None:
                p.kill()
                p.wait()
        import shutil; shutil.rmtree(self.bin, ignore_errors=True)

    def _spawn(self, exe, home):
        import subprocess
        p = subprocess.Popen([exe], env={"CODEX_HOME": home},
                             stdin=subprocess.DEVNULL)
        self.procs.append(p)
        return p

    def _wait_for_exit(self, p, seconds=5):
        import subprocess
        try:
            p.wait(timeout=seconds)
        except subprocess.TimeoutExpired:
            pass
        return p.poll() is not None

    def test_leaving_stops_codex_daemons_on_the_sandbox_home_only(self):
        other_home = tempfile.mkdtemp(prefix="adapterprobe-other-")
        try:
            with mock.patch.object(AgentSandbox, "_copy_credentials"):
                for keep in (False, True):
                    with AgentSandbox(keep=keep) as sb:
                        ours = self._spawn(self.codex, sb.codex_home)
                        other_codex = self._spawn(self.codex, other_home)
                        not_codex = self._spawn(self.not_codex, sb.codex_home)
                        time.sleep(0.3)   # let each exec finish before the sweep reads ps
                    if keep:
                        import shutil; shutil.rmtree(sb.root)
                    self.assertTrue(self._wait_for_exit(ours), f"keep={keep}")
                    self.assertIsNone(other_codex.poll(), f"keep={keep}")
                    self.assertIsNone(not_codex.poll(), f"keep={keep}")
        finally:
            os.rmdir(other_home)


class ChildEnvTests(unittest.TestCase):
    """`child_env` needs no live agent — it is pure environment bookkeeping."""

    def test_strips_every_claude_session_marker_even_when_present(self):
        fake = {name: "1" for name in _CLAUDE_SESSION_MARKERS}
        with mock.patch.dict(os.environ, fake):
            with AgentSandbox() as sb:
                child = sb.child_env("claude")
        for name in _CLAUDE_SESSION_MARKERS:
            self.assertNotIn(name, child, name)

    def test_still_carries_the_sandboxed_config_dir(self):
        with AgentSandbox() as sb:
            child = sb.child_env("claude")
        self.assertEqual(child["CLAUDE_CONFIG_DIR"], sb.claude_home)

    def test_forces_session_persistence_for_claude_only(self):
        with AgentSandbox() as sb:
            self.assertEqual(
                sb.child_env("claude")["CLAUDE_CODE_FORCE_SESSION_PERSISTENCE"], "1")
            self.assertNotIn(
                "CLAUDE_CODE_FORCE_SESSION_PERSISTENCE", sb.child_env("codex"))

    def test_codex_still_gets_its_own_home_var(self):
        with AgentSandbox() as sb:
            self.assertEqual(sb.child_env("codex")["CODEX_HOME"], sb.codex_home)

    def test_the_markers_are_actually_gone_from_this_process_afterwards(self):
        # The real fix has to reach `os.environ` itself — a `PtyScreen` forks *this*
        # process, so a marker merely absent from the returned dict is not enough.
        fake = {name: "1" for name in _CLAUDE_SESSION_MARKERS}
        with mock.patch.dict(os.environ, fake):
            with AgentSandbox() as sb:
                sb.child_env("claude")
            for name in _CLAUDE_SESSION_MARKERS:
                self.assertNotIn(name, os.environ, name)


if __name__ == "__main__":
    unittest.main()
