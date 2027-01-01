"""Functional regression checks for relocatable macOS packaging boundaries."""

import hashlib
import importlib.util
import json
import os
import plistlib
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location("app_bundle", ROOT / "scripts/verify_macos_bundle.py")
bundle = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bundle)


def native(dependencies=(), rpaths=(), archs=("arm64",)):
    return {"dependencies": list(dependencies), "rpaths": list(rpaths), "archs": list(archs)}


class MacAppBundleTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.root = ROOT / "temp/macos-app-bundle-test"
        cls.root.mkdir(parents=True, exist_ok=True)

    @classmethod
    def tearDownClass(cls):
        if not any(cls.root.iterdir()):
            cls.root.rmdir()

    def setUp(self):
        self.workspace = tempfile.TemporaryDirectory(prefix="case-", dir=self.root)
        self.addCleanup(self.workspace.cleanup)
        self.work = Path(self.workspace.name).resolve()
        self.app = self.work / "番组 Today.app"
        self.main = self.file("Contents/MacOS/app")
        self.helper = self.file("Contents/Helpers/bt_download")
        self.lan = self.file("Contents/Helpers/bt_lan")
        self.main.chmod(0o755)
        self.helper.chmod(0o755)
        self.lan.chmod(0o755)

    def file(self, relative, content=b"\xcf\xfa\xed\xfe fixture, never executed"):
        path = self.app / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(content)
        return path

    def engine(self):
        for name in ("THIRD_PARTY_NOTICES.txt", "licenses/curl.txt", "sbom.spdx.json"):
            content = b'{"spdxVersion":"SPDX-2.3"}' if name.endswith("json") else b"license"
            self.file("Contents/Resources/bt_download/" + name, content)
        manifest = {"schemaVersion": 1, "architecture": "arm64", "minimumSystemVersion": "15.0", "files": []}
        for source in ("bt_download", "THIRD_PARTY_NOTICES.txt", "licenses/curl.txt", "sbom.spdx.json"):
            destination = "Helpers/bt_download" if source == "bt_download" else "Resources/bt_download/" + source
            manifest["files"].append({"source": source, "bundlePath": destination,
                                      "sha256": hashlib.sha256((self.app / "Contents" / destination).read_bytes()).hexdigest()})
        path = self.app / "Contents/Resources/bt_download/runtime-manifest.json"
        path.write_text(json.dumps(manifest))
        return path, manifest

    def test_version_comparison_pads_components(self):
        self.assertEqual(bundle.version("15"), bundle.version("15.0.0"))
        self.assertLess(bundle.version("14.9"), bundle.version("15.0"))
        for value in ("15.0-beta", "15.0.0.1", None):
            with self.assertRaises(ValueError):
                bundle.version(value)

    def test_framework_version_symlinks_are_preserved_and_not_walked_twice(self):
        binary = self.file("Contents/Frameworks/Test.framework/Versions/A/Test")
        framework = binary.parents[2]
        (framework / "Versions/Current").symlink_to("A", target_is_directory=True)
        (framework / "Test").symlink_to(Path("Versions/Current/Test"))
        entries = bundle.bundle_entries(self.app)
        self.assertEqual(sum(bundle.is_macho(path) for path in entries), 4)
        records = bundle.inventory(self.app, entries)["files"]
        link = next(item for item in records if item["path"].endswith("Versions/Current"))
        self.assertEqual(link["symlink"], "A")

    def test_external_and_absolute_symlinks_are_rejected(self):
        outside = self.work / "outside"
        outside.write_text("external")
        link = self.app / "escape"
        link.symlink_to("../outside")
        with self.assertRaisesRegex(ValueError, "escapes"):
            bundle.bundle_entries(self.app)
        link.unlink()
        link.symlink_to(self.main)
        with self.assertRaisesRegex(ValueError, "Absolute symlink"):
            bundle.bundle_entries(self.app)

    def test_engine_manifest_uses_current_signed_helper_hash(self):
        path, manifest = self.engine()
        manifest["files"][0]["sourceSha256"] = "pre-signing hash is informational"
        path.write_text(json.dumps(manifest))
        bundle.validate_engine(self.app)
        self.helper.write_bytes(b"changed after signing")
        with self.assertRaisesRegex(ValueError, "checksum"):
            bundle.validate_engine(self.app)

    def test_engine_accepts_real_lower_target_metadata_without_relabeling(self):
        path, manifest = self.engine()
        manifest["minimumSystemVersion"] = "13.0"
        path.write_text(json.dumps(manifest))
        before = path.read_bytes()
        bundle.validate_engine(self.app)
        self.assertEqual(path.read_bytes(), before)
        manifest["minimumSystemVersion"] = "16.0"
        path.write_text(json.dumps(manifest))
        with self.assertRaisesRegex(ValueError, "runtime manifest"):
            bundle.validate_engine(self.app)

    def prepare_app(self, minimum="15.0"):
        self.engine()
        for resource in ("FlutterMacOS.framework", "App.framework/Resources/flutter_assets"):
            (self.app / "Contents/Frameworks" / resource).mkdir(parents=True, exist_ok=True)
        plist = {"CFBundleExecutable": "app", "CFBundlePackageType": "APPL",
                 "CFBundleIdentifier": "test.bangumi.today", "CFBundleShortVersionString": "1.0",
                 "CFBundleVersion": "1", "LSMinimumSystemVersion": minimum}
        self.file("Contents/Info.plist", plistlib.dumps(plist))

    def test_app_requires_exact_current_minimum_system_version(self):
        for minimum in ("13.0", "14.0", "16.0"):
            self.prepare_app(minimum)
            with self.assertRaisesRegex(ValueError, "must be macOS 15.0"):
                bundle.validate(self.app)
        self.prepare_app()
        with patch.object(bundle, "native_info", return_value=native()), \
                patch.object(bundle, "validate_signature") as signature, patch.object(bundle, "tool"):
            self.assertEqual(bundle.validate(self.app, distribution=True)[2], 3)
            signature.assert_any_call(self.lan, True, True)

    def test_app_requires_lan_executable(self):
        self.prepare_app()
        with patch.object(bundle.os, "access", side_effect=lambda path, mode: path != self.lan):
            with self.assertRaisesRegex(ValueError, "non-executable Mach-O.*bt_lan"):
                bundle.validate(self.app)
        self.lan.unlink()
        with self.assertRaisesRegex(FileNotFoundError, "bt_lan"):
            bundle.validate(self.app)
        self.lan.symlink_to(self.helper.name)
        with self.assertRaisesRegex(ValueError, "Symlink.*bt_lan"):
            bundle.validate(self.app)
        self.lan.unlink()
        self.lan.write_bytes(b"not a Mach-O")
        self.lan.chmod(0o755)
        with self.assertRaisesRegex(ValueError, "non-executable Mach-O.*bt_lan"):
            bundle.validate(self.app)

    def test_lan_must_be_thin_arm64_and_resolve_its_own_dependencies(self):
        self.prepare_app()
        info = {self.main: native(rpaths=["@executable_path/../Frameworks"]),
                self.helper: native(), self.lan: native(archs=["arm64", "x86_64"])}
        with patch.object(bundle, "native_info", side_effect=info.__getitem__):
            with self.assertRaisesRegex(ValueError, "bt_lan must be a thin arm64"):
                bundle.validate(self.app)
            library = self.file("Contents/Frameworks/libMain.dylib")
            info[library] = native()
            info[self.lan] = native(["@rpath/libMain.dylib"])
            with self.assertRaisesRegex(ValueError, "Unresolved.*bt_lan"):
                bundle.validate(self.app)

    def test_engine_manifest_rejects_traversal_and_missing_license(self):
        path, manifest = self.engine()
        manifest["files"][0]["source"] = "../escape"
        path.write_text(json.dumps(manifest))
        with self.assertRaisesRegex(ValueError, "manifest path"):
            bundle.validate_engine(self.app)
        path, manifest = self.engine()
        (self.app / "Contents/Resources/bt_download/licenses/curl.txt").unlink()
        with self.assertRaises(FileNotFoundError):
            bundle.validate_engine(self.app)

    def test_engine_helper_and_metadata_directory_cannot_be_symlinks(self):
        self.engine()
        moved = self.helper.with_name("moved")
        self.helper.rename(moved)
        self.helper.symlink_to("moved")
        with self.assertRaisesRegex(ValueError, "Symlink in engine runtime"):
            bundle.validate_engine(self.app)
        self.helper.unlink()
        moved.rename(self.helper)
        metadata = self.app / "Contents/Resources/bt_download"
        relocated = metadata.with_name("relocated")
        metadata.rename(relocated)
        metadata.symlink_to("relocated", target_is_directory=True)
        with self.assertRaisesRegex(ValueError, "Symlink in engine runtime directory"):
            bundle.validate_engine(self.app)

    @patch.object(bundle, "tool")
    def test_load_command_parser_ignores_install_id_and_accepts_universal(self, tool):
        tool.side_effect = ["x86_64 arm64\n", """header
Load command 0
      cmd LC_ID_DYLIB
     name @rpath/Test.framework/Versions/A/Test (offset 24)
Load command 1
      cmd LC_LOAD_DYLIB
     name /usr/lib/libSystem.B.dylib (offset 24)
Load command 2
      cmd LC_RPATH
     path @loader_path/../.. (offset 12)
Load command 3
      cmd LC_BUILD_VERSION
 platform 1
    minos 13.0
"""]
        info = bundle.native_info(self.main)
        self.assertEqual(info["dependencies"], ["/usr/lib/libSystem.B.dylib"])
        self.assertEqual(info["rpaths"], ["@loader_path/../.."])
        self.assertIn("arm64", info["archs"])

    @patch.object(bundle, "tool")
    def test_native_parser_rejects_wrong_architecture_and_deployment_target(self, tool):
        tool.return_value = "x86_64"
        with self.assertRaisesRegex(ValueError, "arm64"):
            bundle.native_info(self.main)
        tool.side_effect = ["arm64", "header\nLoad command 0\n cmd LC_BUILD_VERSION\n platform 1\n minos 16.0\n"]
        with self.assertRaisesRegex(ValueError, "minimum"):
            bundle.native_info(self.main)

    @patch.object(bundle, "tool")
    def test_native_parser_accepts_current_and_lower_binary_targets(self, tool):
        for minimum in ("13.0", "15.0"):
            tool.side_effect = ["arm64", "header\nLoad command 0\n cmd LC_BUILD_VERSION\n platform 1\n minos " + minimum + "\n"]
            self.assertIn("arm64", bundle.native_info(self.main)["archs"])

    def test_transitive_dependencies_use_inherited_rpaths(self):
        first = self.file("Contents/Frameworks/libFirst.dylib")
        second = self.file("Contents/Frameworks/libSecond.dylib")
        info = {self.main: native(["@rpath/libFirst.dylib"], ["@executable_path/../Frameworks"]),
                self.helper: native(["/usr/lib/libSystem.B.dylib"]), self.lan: native(),
                first: native(["@rpath/libSecond.dylib"]),
                second: native(["@loader_path/libFirst.dylib"])}
        with patch.object(bundle, "native_info", side_effect=info.__getitem__):
            self.assertEqual(bundle.validate_dependencies(self.app, list(info), self.main, self.helper, self.lan), 5)
            second.unlink()
            with self.assertRaisesRegex(ValueError, "Unresolved"):
                bundle.validate_dependencies(self.app, list(info), self.main, self.helper, self.lan)

    def test_absolute_developer_rpath_is_rejected_even_when_unused(self):
        info = {self.main: native([], ["/Users/developer/build/PackageFrameworks"]),
                self.helper: native(), self.lan: native()}
        with patch.object(bundle, "native_info", side_effect=info.__getitem__):
            with self.assertRaisesRegex(ValueError, "Non-relocatable"):
                bundle.validate_dependencies(self.app, list(info), self.main, self.helper, self.lan)

    def test_homebrew_transitive_dependency_is_rejected(self):
        lib = self.file("Contents/Frameworks/libFirst.dylib")
        info = {self.main: native(["@rpath/libFirst.dylib"], ["@executable_path/../Frameworks"]),
                self.helper: native(), self.lan: native(), lib: native(["/opt/homebrew/lib/libcurl.dylib"])}
        with patch.object(bundle, "native_info", side_effect=info.__getitem__):
            with self.assertRaisesRegex(ValueError, "Non-relocatable"):
                bundle.validate_dependencies(self.app, list(info), self.main, self.helper, self.lan)

    def test_relative_rpath_cannot_escape_bundle(self):
        with self.assertRaisesRegex(ValueError, "escapes"):
            bundle.expand_path("@loader_path/../../../outside", self.main, self.main, self.app)

    @patch.object(bundle, "tool")
    def test_distribution_requires_developer_id_timestamp_and_hardened_executable(self, tool):
        for details, error in (("Signature=adhoc", "Developer ID"),
                               ("Authority=Developer ID Application: Test", "timestamp"),
                               ("Authority=Developer ID Application: Test\nTimestamp=Now\nflags=0x0(none)", "Hardened")):
            tool.return_value = details
            with self.assertRaisesRegex(ValueError, error):
                bundle.validate_signature(self.main, True, True)
        tool.return_value = "Authority=Developer ID Application: Test\nTimestamp=Now\nflags=0x10000(runtime)"
        bundle.validate_signature(self.main, True, True)
        self.assertIn("anchor apple generic", tool.call_args_list[-2].args)

    def test_whole_app_manifest_detects_content_and_executable_mode_changes(self):
        before = bundle.inventory(self.app, bundle.bundle_entries(self.app))
        self.main.chmod(0o644)
        after = bundle.inventory(self.app, bundle.bundle_entries(self.app))
        self.assertNotEqual(before, after)
        self.assertEqual(bundle.external_manifest(self.work / "bundle.json", self.app), self.work / "bundle.json")
        with self.assertRaisesRegex(ValueError, "outside"):
            bundle.external_manifest(self.app / "bundle.json", self.app)


if __name__ == "__main__":
    unittest.main()
