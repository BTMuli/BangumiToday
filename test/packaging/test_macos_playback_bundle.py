"""Functional checks for pinned playback embedding and atomic replacement."""

import hashlib
import importlib.util
import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location(
    "macos_playback_embedding", ROOT / "scripts/embed_macos_playback.py")
embedding = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(embedding)


def digest(value):
    return hashlib.sha256(value).hexdigest()


def write(root, name, value):
    path = root / name
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(value)
    return path


class PlaybackBundleTest(unittest.TestCase):
    def setUp(self):
        temporary = ROOT / "temp/macos-janai-native-check/embed"
        temporary.mkdir(parents=True, exist_ok=True)
        self.temporary = tempfile.TemporaryDirectory(dir=temporary)
        self.root = Path(self.temporary.name)
        self.runtime = self.root / "runtime"
        self.models = self.root / "models"
        self.contents = self.root / "Test.app/Contents"
        self.runtime.mkdir()
        self.models.mkdir()
        self.make_models()
        self.make_runtime()
        self.make_framework(self.contents / "Frameworks/Mpv.framework", "Mpv", b"old mpv")
        self.native = patch.object(embedding, "native_info", side_effect=self.native_info)
        self.native.start()
        self.addCleanup(self.native.stop)
        self.addCleanup(self.temporary.cleanup)

    def make_framework(self, root, name, binary):
        write(root, f"Versions/A/{name}", binary)
        write(root, "Versions/A/Resources/Info.plist", b"framework metadata")
        write(root, "Versions/A/_CodeSignature/CodeResources", b"raw signature")
        (root / "Versions/Current").symlink_to("A")
        (root / name).symlink_to(f"Versions/Current/{name}")
        (root / "Resources").symlink_to("Versions/Current/Resources")

    def make_models(self):
        lock = json.loads((ROOT / "windows/playback/inference/dependencies.lock.json").read_text())
        entries = {record["id"]: record for record in lock["files"]}
        manifest = {"schemaVersion": 1, "conversionVersion": "native-pixel-rearrange-v2",
                    "minimumMacOS": "15.0", "tools": {
                        "numpy": "2.5.5", "onnx": "1.23.2", "onnxruntime": "1.24.4",
                        "coremltools": "9.0"},
                    "files": [], "models": []}
        for name in ("NOTICE.txt", "licenses/AnimeJaNai.txt"):
            content = ("fixture " + name).encode()
            write(self.models, name, content)
            manifest["files"].append({"path": name, "bytes": len(content), "sha256": digest(content)})
        for identifier, slot in (("performance", 1), ("balanced", 2)):
            for width, height in ((1280, 720), (1920, 1080)):
                package = f"{identifier}-{width}x{height}.mlpackage"
                record = {"id": identifier, "slot": slot, "width": width, "height": height,
                          "outputWidth": width * 2, "outputHeight": height * 2,
                          "sourceSha256": entries[identifier]["sha256"],
                          "modelPath": package, "specificationVersion": 9,
                          "inputName": "input", "outputName": "output",
                          "dataType": "float16", "layout": "NCHW",
                          "validation": {"nativeCoreML": True, "nativePixelRearrange": True},
                          "files": []}
                for suffix in ("Manifest.json", "Data/model.mlmodel"):
                    path = package + "/" + suffix
                    content = ("fixture " + path).encode()
                    write(self.models, path, content)
                    record["files"].append({"path": path, "bytes": len(content), "sha256": digest(content)})
                manifest["models"].append(record)
        (self.models / "manifest.json").write_text(json.dumps(manifest))

    def make_runtime(self):
        overlay = ROOT / "macos/playback/mpv"
        lock = json.loads((overlay / "source.lock.json").read_text())
        write(self.runtime, "libmpv.2.dylib", b"new mpv")
        write(self.runtime, "libbt_animejanai.dylib", b"new shim")
        sdk = {"schemaVersion": 1, "provenance": "fixture SDK", "files": {}}
        write(self.runtime, "sdk-manifest.json", json.dumps(sdk).encode())
        write(self.runtime, "licenses/mpv/Copyright", b"fixture source license")
        self.make_framework(self.runtime / "dependencies/Foo.framework", "Foo", b"raw dependency")
        files, links = embedding.inventory(self.runtime)
        self.record = {
            "schemaVersion": 1, "kind": "bangumi-macos-playback-runtime",
            "architecture": "arm64", "minimumMacOS": "15.0", "shimABI": 1,
            "mpvVersion": lock["version"], "mpvRevision": lock["revision"],
            "sdkProvenance": sdk["provenance"],
            "sdkManifestSha256": embedding.sha256(self.runtime / "sdk-manifest.json"),
            "overlay": {name: embedding.sha256(overlay / name) for name in (
                "source.lock.json", "apply_overlay.py", "vf_bt_animejanai.c")},
            "abiHeaderSha256": embedding.sha256(ROOT / "macos/playback/inference/aji_macos.h"),
            "files": files, "symlinks": links,
            "frameworkDependencies": [{"installName": "@rpath/Foo.framework/Versions/A/Foo",
                "bundlePath": "dependencies/Foo.framework",
                "binaryPath": "dependencies/Foo.framework/Versions/A/Foo",
                "sha256": files["dependencies/Foo.framework/Versions/A/Foo"]}],
        }
        self.save_record()

    def save_record(self):
        (self.runtime / "manifest.json").write_text(json.dumps(self.record))

    @staticmethod
    def native_info(path):
        if path.name in ("libmpv.2.dylib", "Mpv"):
            identifier = embedding.MPV_ID
            dependencies = ["@rpath/Foo.framework/Versions/A/Foo"]
            archs = ["arm64"]
        elif path.name == "libbt_animejanai.dylib":
            identifier, dependencies, archs = embedding.SHIM_ID, [], ["arm64"]
        else:
            identifier = "@rpath/Foo.framework/Versions/A/Foo"
            dependencies, archs = [], ["x86_64", "arm64"]
        return {"id": identifier, "dependencies": dependencies + ["/usr/lib/libSystem.B.dylib"],
                "rpaths": ["@loader_path/../../.."], "archs": archs, "minimum": (15, 0, 0)}

    @staticmethod
    def fake_sign(path, identity, hardened):
        if path.suffix == ".framework":
            binary = path / "Versions/A" / path.stem
            write(path, "Versions/A/_CodeSignature/CodeResources", b"signed resources")
        else:
            binary = path
        binary.write_bytes(binary.read_bytes() + b" signed")

    def embed(self, **kwargs):
        with patch.object(embedding, "sign", side_effect=self.fake_sign):
            return embedding.embed(self.runtime, self.models, self.contents, **kwargs)

    def test_embeds_signed_runtime_in_existing_mpv_framework(self):
        result = self.embed()
        self.assertEqual((self.contents / embedding.MPV_BINARY).read_bytes(), b"new mpv signed")
        self.assertTrue((self.contents / "Frameworks/Foo.framework/Foo").is_symlink())
        self.assertNotIn(embedding.sha256(self.contents / embedding.MPV_BINARY),
                         self.record["files"].values())
        with patch.object(embedding, "tool", return_value=""):
            self.assertEqual(embedding.validate_embedded(self.contents), result)

    def test_reembedding_uses_raw_dependencies_without_signed_hash_drift(self):
        self.embed()
        self.embed()
        binary = self.contents / "Frameworks/Foo.framework/Versions/A/Foo"
        self.assertEqual(binary.read_bytes(), b"raw dependency signed")

    def test_source_hash_and_unlisted_file_are_rejected(self):
        write(self.runtime, "libmpv.2.dylib", b"tampered")
        with self.assertRaisesRegex(ValueError, "changed files"):
            embedding.validate_runtime(self.runtime)
        self.assertEqual((self.contents / embedding.MPV_BINARY).read_bytes(), b"old mpv")

    def test_overlay_and_abi_pin_are_rejected(self):
        self.record["abiHeaderSha256"] = "0" * 64
        self.save_record()
        with self.assertRaisesRegex(ValueError, "ABI changed"):
            embedding.validate_runtime(self.runtime)

    def test_escaping_framework_symlink_is_rejected(self):
        link = self.runtime / "dependencies/Foo.framework/Resources"
        link.unlink()
        link.symlink_to(self.models, target_is_directory=True)
        with self.assertRaisesRegex(ValueError, "symlink"):
            embedding.validate_runtime(self.runtime)

    def test_unknown_native_dependency_is_rejected(self):
        original = self.native_info
        def unexpected(path):
            result = original(path)
            result["dependencies"].append("/opt/homebrew/lib/untrusted.dylib")
            return result
        with patch.object(embedding, "native_info", side_effect=unexpected):
            with self.assertRaisesRegex(ValueError, "Unlisted playback dependency"):
                embedding.validate_runtime(self.runtime)

    def test_model_tamper_is_rejected_before_install(self):
        write(self.models, "NOTICE.txt", b"tampered")
        with self.assertRaisesRegex(ValueError, "checksum mismatch"):
            self.embed()
        self.assertEqual((self.contents / embedding.MPV_BINARY).read_bytes(), b"old mpv")

    def test_previous_model_conversion_is_rejected(self):
        path = self.models / "manifest.json"
        manifest = json.loads(path.read_text())
        manifest["conversionVersion"] = "pixel-unshuffle-rank4-v1"
        path.write_text(json.dumps(manifest))
        with self.assertRaisesRegex(ValueError, "conversion version differs"):
            embedding.validate_models(self.models)

    def test_sign_failure_preserves_existing_bundle(self):
        with patch.object(embedding, "sign", side_effect=subprocess.CalledProcessError(1, "codesign")):
            with self.assertRaises(subprocess.CalledProcessError):
                embedding.embed(self.runtime, self.models, self.contents)
        self.assertEqual((self.contents / embedding.MPV_BINARY).read_bytes(), b"old mpv")
        self.assertFalse((self.contents / embedding.METADATA).exists())

    def test_mid_replacement_failure_rolls_back_every_tree(self):
        original = os.replace
        def fail_once(source, target):
            if str(source).endswith("Frameworks/bt_animejanai"):
                raise OSError("fixture replacement failure")
            return original(source, target)
        with patch.object(embedding.os, "replace", side_effect=fail_once):
            with self.assertRaisesRegex(OSError, "replacement failure"):
                self.embed()
        self.assertEqual((self.contents / embedding.MPV_BINARY).read_bytes(), b"old mpv")
        self.assertFalse((self.contents / "Frameworks/bt_animejanai").exists())

    def test_signed_output_tamper_and_unlisted_metadata_are_rejected(self):
        self.embed()
        extra = write(self.contents, embedding.METADATA + "/extra", b"unexpected")
        with self.assertRaisesRegex(ValueError, "Unlisted files"):
            embedding.validate_embedded(self.contents, verify_signatures=False)
        extra.unlink()
        write(self.contents, embedding.SHIM_BINARY, b"tampered")
        with self.assertRaisesRegex(ValueError, "resized"):
            embedding.validate_embedded(self.contents, verify_signatures=False)

    def test_ordinary_bundle_and_partial_runtime(self):
        self.assertIsNone(embedding.validate_embedded(self.contents))
        (self.contents / "Frameworks/bt_animejanai").mkdir()
        with self.assertRaisesRegex(ValueError, "Partial"):
            embedding.validate_embedded(self.contents)

    def test_validate_inputs_cli_needs_no_xcode_environment(self):
        argv = ["embed_macos_playback.py", "--validate-inputs", "--runtime", str(self.runtime),
                "--models", str(self.models)]
        with patch("sys.argv", argv), patch.dict(os.environ, {}, clear=True):
            embedding.main()


if __name__ == "__main__":
    unittest.main()
