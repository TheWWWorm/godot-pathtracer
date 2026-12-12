"""Install and update the addon in a disposable Godot project."""
import pathlib
import runpy
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

SCRIPT = pathlib.Path(__file__).with_name("vendor.py")


class VendorTest(unittest.TestCase):
    def setUp(self):
        project = tempfile.TemporaryDirectory()
        self.addCleanup(project.cleanup)
        self.game = pathlib.Path(project.name)
        (self.game / "project.godot").touch()
        self.addon = self.game / "addons" / "godot_pathtracer"
        self.install()

    def install(self, *args, success=True):
        result = subprocess.run([sys.executable, SCRIPT, self.game, *args], capture_output=True, text=True)
        self.assertEqual(result.returncode == 0, success, result.stdout + result.stderr)

    def test_project_uids_survive_an_update(self):
        version = (self.addon / "VERSION").read_text()
        local = self.addon / "pt_compositor.gd.uid"
        local.write_text("uid://bvfl55sutkkqf\n")
        missing = self.addon / "pt_mips.gd.uid"
        missing.unlink()
        self.install()
        self.assertEqual(local.read_text(), "uid://bvfl55sutkkqf\n")
        self.assertTrue(missing.read_text().startswith("uid://"))
        self.assertEqual((self.addon / "VERSION").read_text(), version)

    def test_local_changes_are_protected(self):
        script = self.addon / "pt_tracer.gd"
        original = script.read_bytes()
        script.write_bytes(original + b"\n# local edit\n")
        self.install(success=False)
        self.assertEqual(script.read_bytes(), original + b"\n# local edit\n")
        self.install("--force")
        self.assertEqual(script.read_bytes(), original)

    def test_failed_install_keeps_the_previous_copy(self):
        install = runpy.run_path(str(SCRIPT))["install"]
        rename = pathlib.Path.rename
        previous = {p.name: p.read_bytes() for p in self.addon.iterdir() if p.is_file()}

        def fail_on_new(path, destination):
            if path.name == "new":
                raise PermissionError("locked")
            return rename(path, destination)

        with mock.patch.object(pathlib.Path, "rename", fail_on_new):
            with self.assertRaises(PermissionError):
                install(self.game)
        self.assertEqual(previous, {p.name: p.read_bytes() for p in self.addon.iterdir() if p.is_file()})
        self.assertEqual(list(self.addon.parent.iterdir()), [self.addon])

    def test_source_project_cannot_replace_itself(self):
        install = runpy.run_path(str(SCRIPT))["install"]
        with mock.patch.dict(install.__globals__, ADDON=self.addon):
            with self.assertRaisesRegex(SystemExit, "own source project"):
                install(self.game, force=True)


if __name__ == "__main__":
    unittest.main()
