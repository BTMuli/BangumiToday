"""Functional checks for the engine install metadata and Xcode embed boundary."""

import hashlib
import importlib.util
import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
ENGINE_VERSION = json.loads((ROOT / "repos/bt_download/vcpkg.json").read_text(encoding="utf-8"))["version-semver"]


def module(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    result = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(result)
    return result


metadata = module("macos_metadata", ROOT / "repos/bt_download/cmake/generate_macos_metadata.py")
embedding = module("macos_embedding", ROOT / "scripts/embed_macos_engine.py")


class EngineBundleTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.root = ROOT / "temp/macos-engine-bundle-test"
        cls.root.mkdir(parents=True, exist_ok=True)

    @classmethod
    def tearDownClass(cls):
        if not any(cls.root.iterdir()):
            cls.root.rmdir()

    def setUp(self):
        self.workspace = tempfile.TemporaryDirectory(prefix="case-", dir=self.root)
        self.addCleanup(self.workspace.cleanup)
        self.work = Path(self.workspace.name)
        self.runtime = self.work / "运行时 with spaces"
        self.runtime.mkdir()
        self.helper = self.runtime / "bt_download"
        self.helper.write_bytes(b"Mach-O fixture, never executed")
        self.helper.chmod(0o755)
        self.installed = self.work / "installed"
        (self.installed / "vcpkg").mkdir(parents=True)
        records = []
        for name in ["curl", "libtorrent", "openssl", "zlib", "nlohmann-json", "boost-asio"]:
            records.append(f"Package: {name}\nVersion: 1.2.3\nArchitecture: arm64-osx\nStatus: install ok installed")
            share = self.installed / "arm64-osx/share" / name
            share.mkdir(parents=True)
            (share / "copyright").write_text(f"{name} license text\n")
        (self.installed / "vcpkg/status").write_text("\n\n".join(records))
        metadata.generate(self.runtime, self.installed, "arm64-osx", ENGINE_VERSION)
        self.contents = self.work / "番组 Today.app/Contents"

    def manifest(self):
        return json.loads((self.runtime / "runtime-manifest.json").read_text())

    def write_manifest(self, value):
        (self.runtime / "runtime-manifest.json").write_text(json.dumps(value))

    def test_metadata_contains_all_installed_dependency_licenses(self):
        sbom = json.loads((self.runtime / "sbom.spdx.json").read_text())
        self.assertEqual(sbom["spdxVersion"], "SPDX-2.3")
        engine = next(p for p in sbom["packages"] if p["name"] == "bt_download")
        self.assertEqual(engine["versionInfo"], ENGINE_VERSION)
        self.assertIn("boost-asio", [p["name"] for p in sbom["packages"]])
        self.assertTrue((self.runtime / "licenses/boost-asio.txt").is_file())
        self.assertEqual(self.manifest()["architecture"], "arm64")
        self.assertEqual(self.manifest()["minimumSystemVersion"], "15.0")

    @patch.object(embedding, "validate_native")
    def test_previous_lower_target_runtime_is_verified_without_relabeling(self, native):
        manifest = self.manifest()
        manifest["minimumSystemVersion"] = "13.0"
        self.write_manifest(manifest)
        previous = (self.runtime / "runtime-manifest.json").read_bytes()
        self.assertEqual(embedding.validate_runtime(self.runtime)["minimumSystemVersion"], "13.0")
        embedding.embed(self.runtime, self.contents)
        self.assertEqual((self.runtime / "runtime-manifest.json").read_bytes(), previous)
        shipped = json.loads((self.contents / "Resources/bt_download/runtime-manifest.json").read_text())
        self.assertEqual(shipped["minimumSystemVersion"], "13.0")
        native.assert_called()
        manifest["minimumSystemVersion"] = "16.0"
        self.write_manifest(manifest)
        with self.assertRaisesRegex(ValueError, "runtime manifest"):
            embedding.validate_runtime(self.runtime)

    def test_build_only_management_port_remains_in_sbom_without_fake_license(self):
        status = self.installed / "vcpkg/status"
        status.write_text(status.read_text() + "\n\nPackage: boost-uninstall\nVersion: 1.91.0\nArchitecture: arm64-osx\nStatus: install ok installed")
        info = self.installed / "vcpkg/info"
        info.mkdir()
        inventory = info / "boost-uninstall_1.91.0_arm64-osx.list"
        inventory.write_text("arm64-osx/\narm64-osx/share/boost/\narm64-osx/share/boost/vcpkg-cmake-wrapper.cmake\narm64-osx/share/boost-uninstall/vcpkg.spdx.json\narm64-osx/share/boost-uninstall/vcpkg_abi_info.txt\n")
        metadata.generate(self.runtime, self.installed, "arm64-osx", ENGINE_VERSION)
        sbom = json.loads((self.runtime / "sbom.spdx.json").read_text())
        package = next(p for p in sbom["packages"] if p["name"] == "boost-uninstall")
        self.assertIn("Build-only package", package["comment"])
        self.assertFalse((self.runtime / "licenses/boost-uninstall.txt").exists())
        inventory.write_text(inventory.read_text() + "arm64-osx/lib/libunexpected.a\n")
        with self.assertRaisesRegex(FileNotFoundError, "copyright"):
            metadata.generate(self.runtime, self.installed, "arm64-osx", ENGINE_VERSION)

    def test_runtime_dependency_without_copyright_still_fails_metadata_generation(self):
        (self.installed / "arm64-osx/share/curl/copyright").unlink()
        with self.assertRaisesRegex(FileNotFoundError, "copyright"):
            metadata.generate(self.runtime, self.installed, "arm64-osx", ENGINE_VERSION)

    @patch.object(embedding, "validate_native")
    def test_embed_is_repeatable_and_preserves_other_app_resources(self, native):
        embedding.embed(self.runtime, self.contents)
        unrelated = self.contents / "Resources/FlutterAssets"
        unrelated.write_text("keep")
        stale = self.contents / "Resources/bt_download/stale.txt"
        stale.write_text("old engine metadata")
        embedding.embed(self.runtime, self.contents)
        self.assertEqual(unrelated.read_text(), "keep")
        self.assertFalse(stale.exists())
        shipped = self.contents / "Helpers/bt_download"
        self.assertEqual(shipped.read_bytes(), self.helper.read_bytes())
        manifest = json.loads((self.contents / "Resources/bt_download/runtime-manifest.json").read_text())
        for file in manifest["files"]:
            actual = (self.contents / file["bundlePath"]).read_bytes()
            self.assertEqual(hashlib.sha256(actual).hexdigest(), file["sha256"])
        native.assert_called()

    @patch.object(embedding, "validate_native")
    def test_tampering_fails_before_replacing_previous_bundle(self, _):
        embedding.embed(self.runtime, self.contents)
        previous = (self.contents / "Helpers/bt_download").read_bytes()
        self.helper.write_bytes(b"tampered")
        with self.assertRaisesRegex(ValueError, "checksum"):
            embedding.embed(self.runtime, self.contents)
        self.assertEqual((self.contents / "Helpers/bt_download").read_bytes(), previous)

    def test_manifest_cannot_escape_runtime_or_bundle(self):
        manifest = self.manifest()
        manifest["files"][0]["source"] = "../outside"
        self.write_manifest(manifest)
        with self.assertRaisesRegex(ValueError, "source path"):
            embedding.validate_runtime(self.runtime)

    def test_missing_license_and_unlisted_libraries_are_rejected(self):
        (self.runtime / "licenses/curl.txt").unlink()
        with self.assertRaises(ValueError):
            embedding.validate_runtime(self.runtime)
        metadata.generate(self.runtime, self.installed, "arm64-osx", ENGINE_VERSION)
        (self.runtime / "unbundled.dylib").write_bytes(b"external")
        with self.assertRaisesRegex(ValueError, "unlisted"):
            embedding.validate_runtime(self.runtime)

    def test_non_executable_helper_is_rejected(self):
        self.helper.chmod(0o644)
        with self.assertRaisesRegex(ValueError, "not executable"):
            embedding.validate_runtime(self.runtime)

    @patch.object(embedding, "tool")
    def test_native_probe_rejects_architecture_homebrew_and_high_target(self, native):
        native.return_value = "x86_64"
        with self.assertRaisesRegex(ValueError, "arm64"):
            embedding.validate_native(self.helper)
        native.side_effect = ["arm64", "helper:\n\t/opt/homebrew/lib/libcurl.dylib (compatibility 1.0)\n"]
        with self.assertRaisesRegex(ValueError, "Non-system"):
            embedding.validate_native(self.helper)
        native.side_effect = ["arm64", "helper:\n\t/usr/lib/libc++.1.dylib (compatibility 1.0)", "", "platform MACOS\n minos 16.0"]
        with self.assertRaisesRegex(ValueError, "16.0"):
            embedding.validate_native(self.helper)

    @patch.object(embedding, "tool")
    def test_native_probe_accepts_existing_and_current_deployment_targets(self, native):
        for minimum in ("13.0", "15.0"):
            native.side_effect = ["arm64", "helper:\n\t/usr/lib/libc++.1.dylib (compatibility 1.0)", "", "platform MACOS\n minos " + minimum]
            embedding.validate_native(self.helper)


if __name__ == "__main__":
    unittest.main()
