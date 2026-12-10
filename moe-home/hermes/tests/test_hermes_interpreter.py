"""configure-hermes.py finds Hermes's own Python wherever Hermes put it.

Ticket #32 (2026-12-08): on a Mac with the Hermes desktop app installed,
Hermes lives under ~/.hermes/installs/<id>/environments/<id>/venv and
~/.hermes/hermes-agent/.hermes/bin/hermes is a small launcher -- there is no
~/.hermes/hermes-agent/.venv. Every Settings › Brain call exited 1 with
"needs PyYAML, and the Hermes venv was not found", so nothing ever saved.

Each case runs the real script as a program with an interpreter that has no
PyYAML (a bare venv), against a scratch home laid out the way one Hermes
install or another lays it out, and asks for --help: that line is printed
only after `import yaml` succeeded, so it is proof the script re-executed
itself into an interpreter that has it.

  python -m unittest moe-home/hermes/tests/test_hermes_interpreter.py
"""

import os
import shutil
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPT = os.path.join(os.path.dirname(HERE), "configure-hermes.py")


def has_yaml(python):
    return subprocess.run([python, "-c", "import yaml"], stdout=subprocess.DEVNULL,
                          stderr=subprocess.DEVNULL).returncode == 0


class HermesInterpreter(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if not has_yaml(sys.executable):
            raise unittest.SkipTest("this interpreter has no PyYAML to stand in for Hermes's")
        cls.work = tempfile.mkdtemp(prefix="moe-interp-")
        bare = os.path.join(cls.work, "bare")
        subprocess.run([sys.executable, "-m", "venv", "--without-pip", bare], check=True)
        cls.bare = os.path.join(bare, "bin", "python")
        if has_yaml(cls.bare):
            raise unittest.SkipTest("a bare venv here still imports PyYAML")

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.work, ignore_errors=True)

    def setUp(self):
        self.home = tempfile.mkdtemp(prefix="hermes-home-", dir=self.work)

    def stand_in(self, path):
        """An executable at `path` that is a Python with PyYAML."""
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w") as f:
            f.write('#!/bin/sh\nexec "%s" "$@"\n' % sys.executable)
        os.chmod(path, 0o755)
        return path

    def run_script(self):
        env = dict(os.environ)
        env.pop("PYTHONPATH", None)
        # No `hermes` on PATH from this Mac's own install.
        env["PATH"] = "/usr/bin:/bin"
        return subprocess.run([self.bare, SCRIPT, "--hermes-home", self.home, "--help"],
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              universal_newlines=True, env=env, timeout=60)

    def test_the_venv_beside_the_checkout_still_comes_first(self):
        self.stand_in(os.path.join(self.home, "hermes-agent", ".venv", "bin", "python"))
        done = self.run_script()
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("usage", done.stdout.lower())

    def test_the_desktop_apps_managed_environment_is_found(self):
        self.stand_in(os.path.join(self.home, "installs", "a1", "environments", "e1",
                                   "venv", "bin", "python"))
        done = self.run_script()
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("usage", done.stdout.lower())

    def test_the_python_a_launcher_names_is_found(self):
        elsewhere = self.stand_in(os.path.join(self.work, "managed", "bin", "python3.14"))
        launcher = os.path.join(self.home, "hermes-agent", ".hermes", "bin", "hermes")
        os.makedirs(os.path.dirname(launcher))
        with open(launcher, "w") as f:
            f.write('#!/bin/sh\nexec "%s" -I -m hermes_cli.main "$@"\n' % elsewhere)
        os.chmod(launcher, 0o755)
        done = self.run_script()
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("usage", done.stdout.lower())

    def test_an_interpreter_without_pyyaml_is_passed_over(self):
        # The venv path exists but is the bare one; the managed one has it.
        venv = os.path.join(self.home, "hermes-agent", ".venv", "bin")
        os.makedirs(venv)
        os.symlink(self.bare, os.path.join(venv, "python"))
        self.stand_in(os.path.join(self.home, "installs", "a", "environments", "b",
                                   "venv", "bin", "python"))
        done = self.run_script()
        self.assertEqual(done.returncode, 0, done.stderr)

    def test_with_none_it_says_where_it_looked(self):
        done = self.run_script()
        self.assertEqual(done.returncode, 1)
        self.assertIn("no Hermes interpreter that has it was found", done.stderr)


if __name__ == "__main__":
    unittest.main()
