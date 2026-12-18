"""Exercise the local installer with fixture bundles, without running macOS tools."""

import importlib.util
import plistlib
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location("installer", ROOT / "scripts/install_macos_app.py")
installer = importlib.util.module_from_spec(spec)
spec.loader.exec_module(installer)


class MacInstallTest(unittest.TestCase):
    def setUp(self):
        root = ROOT / "temp/macos-install-test"
        root.mkdir(parents=True, exist_ok=True)
        self.addCleanup(lambda: root.rmdir() if not any(root.iterdir()) else None)
        workspace = tempfile.TemporaryDirectory(dir=root)
        self.addCleanup(workspace.cleanup)
        work = Path(workspace.name)
        self.app = work / "番组 Today.app"
        self.manifest = work / "bundle.json"
        self.directory = work / "Applications"
        self.target = self.directory / self.app.name
        (self.app / "Contents").mkdir(parents=True)
        (self.app / "Contents/Info.plist").write_bytes(plistlib.dumps({
            "CFBundleIdentifier": "ink.btmuli.app.bangumiToday",
        }))
        (self.app / "current").touch()
        self.run = patch.object(installer.subprocess, "run", side_effect=self.command)
        self.run.start()
        self.addCleanup(self.run.stop)
        processes = patch.object(installer.subprocess, "check_output", return_value="")
        self.processes = processes.start()
        self.addCleanup(processes.stop)

    def command(self, args, *, check):
        self.assertTrue(check)
        if args[0] == "/usr/bin/ditto":
            shutil.copytree(args[1], args[2])
        else:
            self.assertEqual(args[1].name, "verify_macos_bundle.py")
            self.assertEqual(args[-2:], ["--manifest", self.manifest])
            self.assertTrue((args[2] / "current").exists())

    def install(self):
        installer.install(self.app, self.manifest, self.directory)

    def test_fresh_install_and_update_replace_the_entire_bundle(self):
        self.install()
        (self.target / "old").touch()
        self.install()
        self.assertTrue((self.target / "current").exists())
        self.assertFalse((self.target / "old").exists())
        self.assertEqual(list(self.directory.iterdir()), [self.target])

    def test_verification_failure_preserves_previous_install(self):
        self.install()
        (self.target / "old").touch()
        with patch.object(installer.subprocess, "run", side_effect=[
            None, subprocess.CalledProcessError(1, "verify"),
        ]), self.assertRaises(subprocess.CalledProcessError):
            self.install()
        self.assertTrue((self.target / "old").exists())
        self.assertEqual(list(self.directory.iterdir()), [self.target])

    def test_failed_rename_rolls_back(self):
        self.install()
        (self.target / "old").touch()
        rename = Path.rename

        def fail_candidate(path, dest):
            if path.name == self.app.name and dest == self.target:
                raise OSError("simulated rename failure")
            return rename(path, dest)

        with patch.object(Path, "rename", fail_candidate), self.assertRaises(OSError):
            self.install()
        self.assertTrue((self.target / "old").exists())

    def test_refuses_running_or_unrelated_app(self):
        self.install()
        self.processes.return_value = f"{self.target}/Contents/MacOS/app\n"
        with self.assertRaisesRegex(ValueError, "Quit"):
            self.install()
        self.processes.return_value = ""
        (self.target / "Contents/Info.plist").write_bytes(plistlib.dumps({
            "CFBundleIdentifier": "org.example.other",
        }))
        with self.assertRaisesRegex(ValueError, "identifier"):
            self.install()


if __name__ == "__main__":
    unittest.main()
