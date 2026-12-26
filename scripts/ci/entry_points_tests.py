#!/usr/bin/env python3
from __future__ import annotations

import os
import re
import unittest
from pathlib import Path

CI_DIRECTORY = Path(__file__).parent
SCRIPTS_DIRECTORY = CI_DIRECTORY.parent
WORKFLOWS_DIRECTORY = SCRIPTS_DIRECTORY.parent / ".github" / "workflows"


def entry_points() -> list[Path]:
    """The scripts the workflows and `RELEASING.md` run directly, by path."""
    scripts = [path for path in CI_DIRECTORY.iterdir() if path.suffix in (".sh", ".py") and not path.name.endswith("_tests.py")]
    return sorted(scripts) + [SCRIPTS_DIRECTORY / name for name in ("set-certificate-secrets.sh", "set-provisioning-profile-secret.sh")]


class EntryPointsTests(unittest.TestCase):
    """The workflows run each script by path, so one committed without its executable bit fails only when
    its step first runs, which for the tag and release steps is the first publish."""

    def test_every_entry_point_is_executable(self) -> None:
        for path in entry_points():
            with self.subTest(script=path.name):
                self.assertTrue(os.access(path, os.X_OK), f"{path} is not executable")

    def test_every_entry_point_declares_its_interpreter(self) -> None:
        for path in entry_points():
            with self.subTest(script=path.name):
                first_line = path.read_text(encoding="utf-8").splitlines()[0]
                expected = "#!/usr/bin/env python3" if path.suffix == ".py" else "#!/bin/bash"
                self.assertEqual(first_line, expected)


class NpmInstallTests(unittest.TestCase):
    """An npm package runs beside the release's write token, so a new version must arrive by a commit."""

    def test_every_global_install_names_an_exact_version_and_a_date(self) -> None:
        installs = [
            line.strip()
            for workflow in sorted(WORKFLOWS_DIRECTORY.glob("*.yml"))
            for line in workflow.read_text(encoding="utf-8").splitlines()
            if re.search(r"\bnpm (install|i|add)\b", line)
        ]
        self.assertTrue(installs)
        for install in installs:
            with self.subTest(install=install):
                self.assertRegex(install, r"npm install --global --before \d{4}-\d{2}-\d{2} \S+@\d+\.\d+\.\d+$")

    def test_the_signing_keychain_is_gone_before_npm_runs(self) -> None:
        workflow = (WORKFLOWS_DIRECTORY / "release.yml").read_text(encoding="utf-8")
        deletion = workflow.index("run: scripts/ci/delete-signing-keychain.sh")
        self.assertLess(workflow.index("run: scripts/ci/create-release-zip.sh"), deletion)
        self.assertLess(deletion, workflow.index("uses: actions/setup-node"))
        self.assertLess(deletion, workflow.index("npm install"))


if __name__ == "__main__":
    unittest.main()
