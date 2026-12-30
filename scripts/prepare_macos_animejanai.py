#!/usr/bin/env python3
"""Prepare locked AnimeJaNai Core ML packages on an Apple Silicon Mac.

Run on macOS 15+ with Python 3.12 and requirements-macos-animejanai.txt.
The pinned exporter produces specification 9 / CoreML8 packages requiring
macOS 15+, matching the application's minimum system version. ONNX Runtime
is only a conversion tool: exported packages are compiled and validated with
native Core ML, and the application does not link or redistribute ONNX Runtime.
"""

from __future__ import annotations

import argparse
import copy
import hashlib
import importlib.metadata
import json
import platform
import shutil
import subprocess
import urllib.request
import uuid
from pathlib import Path, PurePosixPath

REPOSITORY = Path(__file__).resolve().parents[1]
LEGACY_VERSION = "native-pixel-rearrange-v2"
CONVERSION_VERSION = "metal-crd4-v3"
MINIMUM_MACOS = "15.0"
TOOL_VERSIONS = {
    "coremltools": "9.0",
    "numpy": "2.5.5",
    "onnx": "1.23.2",
    "onnxruntime": "1.24.4",
}
RESOLUTIONS = ((1280, 720), (1920, 1080))
SLOTS = {"performance": 1, "balanced": 2}
CHAIN_NAMES = (
    "/conv_1/conv_1.0/Reshape",
    "/conv_1/conv_1.0/Transpose",
    "/conv_1/conv_1.0/Reshape_1",
)
COMMON_FILES = ("licenses/AnimeJaNai.txt", "NOTICE.txt")


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def safe_path(root: Path, relative: str) -> Path:
    parts = PurePosixPath(relative).parts
    if (
        not parts
        or relative != "/".join(parts)
        or any(part in ("", ".", "..") for part in parts)
        or PurePosixPath(relative).is_absolute()
        or "\\" in relative
    ):
        raise ValueError(f"Unsafe asset path: {relative!r}")
    target = root.joinpath(*parts)
    if not target.resolve().is_relative_to(root.resolve()):
        raise ValueError(f"Asset escapes its directory: {relative!r}")
    return target


def checked_file(path: Path, entry: dict) -> None:
    if path.is_symlink() or not path.is_file():
        raise ValueError(f"Missing regular asset: {path}")
    if path.stat().st_size != entry["bytes"] or sha256(path) != entry["sha256"]:
        raise ValueError(f"Asset checksum mismatch: {path}")


def locked_entries(lock: dict) -> dict:
    if lock.get("schemaVersion") != 1:
        raise ValueError("Unsupported inference lock schema")
    entries = {entry["id"]: entry for entry in lock["files"]}
    for name in (*SLOTS, "model-license"):
        entry = entries[name]
        if entry.get("provider") or entry.get("package"):
            raise ValueError(f"Expected a source asset for {name}")
        safe_path(Path("/locked-assets"), entry["source"])
    return entries


def download_locked(lock: dict, entry: dict, cache: Path) -> Path:
    cache.mkdir(parents=True, exist_ok=True)
    destination = cache / (entry["sha256"] + ".asset")
    if destination.exists():
        checked_file(destination, entry)
        return destination
    url = lock["modelSource"] + entry["source"]
    if not url.startswith("https://raw.githubusercontent.com/"):
        raise ValueError("Locked assets must use the upstream HTTPS source")
    temporary = destination.with_suffix("." + uuid.uuid4().hex + ".download")
    try:
        with (
            urllib.request.urlopen(url, timeout=60) as source,
            temporary.open("xb") as output,
        ):
            remaining = entry["bytes"]
            while block := source.read(min(1024 * 1024, remaining + 1)):
                remaining -= len(block)
                if remaining < 0:
                    raise ValueError(f"Download exceeds locked size: {entry['id']}")
                output.write(block)
        checked_file(temporary, entry)
        temporary.replace(destination)
    finally:
        temporary.unlink(missing_ok=True)
    return destination


def rewrite_rank4(original, width: int, height: int):
    """Replace the locked graph's CRD PixelUnshuffle, without learned changes.

    Only even, batch-one RGB inputs are accepted: the original reflect Pad is
    then a no-op. Keep output cropping and all reachable learned operations.
    """
    import numpy as np
    import onnx
    from onnx import helper, numpy_helper

    if width <= 0 or height <= 0 or width % 2 or height % 2:
        raise ValueError("Rank-four conversion requires positive even dimensions")
    model = copy.deepcopy(original)
    if len(model.graph.input) != 1 or len(model.graph.output) != 1:
        raise ValueError("Expected one model input and output")
    for value, name in (
        (model.graph.input[0], "input"),
        (model.graph.output[0], "output"),
    ):
        if (
            value.name != name
            or value.type.tensor_type.elem_type != onnx.TensorProto.FLOAT16
        ):
            raise ValueError("Expected locked float16 input/output names")
        if len(value.type.tensor_type.shape.dim) != 4:
            raise ValueError("Expected NCHW model input/output")
    by_name = {node.name: node for node in model.graph.node}
    if len(by_name) != len(model.graph.node):
        raise ValueError("Duplicate graph node names")
    chain = [by_name.get(name) for name in CHAIN_NAMES]
    if any(node is None for node in chain):
        raise ValueError("Locked PixelUnshuffle pattern is missing")
    first, transpose, last = chain
    if [node.op_type for node in chain] != ["Reshape", "Transpose", "Reshape"]:
        raise ValueError("Unexpected PixelUnshuffle operators")
    attrs = {a.name: helper.get_attribute_value(a) for a in transpose.attribute}
    if attrs != {"perm": [0, 1, 3, 5, 2, 4]}:
        raise ValueError("Unexpected PixelUnshuffle channel permutation")
    if (
        list(first.input) != ["/Pad_output_0", "/conv_1/conv_1.0/Concat_output_0"]
        or list(transpose.input) != list(first.output)
        or last.input[0] != transpose.output[0]
    ):
        raise ValueError("PixelUnshuffle graph connections changed")
    for node in (first, last):
        if {a.name: helper.get_attribute_value(a) for a in node.attribute} != {
            "allowzero": 0
        }:
            raise ValueError("Unexpected PixelUnshuffle reshape semantics")
    pad = by_name.get("/Pad")
    if (
        pad is None
        or pad.op_type != "Pad"
        or list(pad.input) != ["input", "/Reshape_1_output_0"]
        or list(pad.output) != ["/Pad_output_0"]
        or {a.name: helper.get_attribute_value(a) for a in pad.attribute}
        != {"mode": b"reflect"}
    ):
        raise ValueError("Locked input padding changed")
    for intermediate in (first.output[0], transpose.output[0]):
        if sum(intermediate in node.input for node in model.graph.node) != 1:
            raise ValueError("PixelUnshuffle intermediate has additional consumers")
    if any(
        value.name in (first.output[0], transpose.output[0])
        for value in model.graph.output
    ):
        raise ValueError("PixelUnshuffle intermediate is externally visible")

    prefix = "bt_macos_rank4_"
    if any(value.name.startswith(prefix) for value in model.graph.initializer):
        raise ValueError("Model is already converted")
    shapes = (
        [3, height // 2, 2, width],
        [6, height // 2, width // 2, 2],
        [1, 12, height // 2, width // 2],
    )
    for index, shape in enumerate(shapes):
        model.graph.initializer.append(
            numpy_helper.from_array(
                np.asarray(shape, dtype=np.int64), f"{prefix}shape{index}"
            )
        )
    replacement = [
        helper.make_node(
            "Reshape", ["input", prefix + "shape0"], [prefix + "r0"], name=prefix + "r0"
        ),
        helper.make_node(
            "Transpose",
            [prefix + "r0"],
            [prefix + "t0"],
            perm=[0, 2, 1, 3],
            name=prefix + "t0",
        ),
        helper.make_node(
            "Reshape",
            [prefix + "t0", prefix + "shape1"],
            [prefix + "r1"],
            name=prefix + "r1",
        ),
        helper.make_node(
            "Transpose",
            [prefix + "r1"],
            [prefix + "t1"],
            perm=[0, 3, 1, 2],
            name=prefix + "t1",
        ),
        helper.make_node(
            "Reshape",
            [prefix + "t1", prefix + "shape2"],
            list(last.output),
            name=prefix + "r2",
        ),
    ]
    nodes = []
    for node in model.graph.node:
        if node.name == CHAIN_NAMES[0]:
            nodes.extend(replacement)
        if node.name not in CHAIN_NAMES:
            nodes.append(node)
    required = {value.name for value in model.graph.output}
    kept = []
    for node in reversed(nodes):
        if required.intersection(node.output):
            kept.append(node)
            required.update(node.input)
    del model.graph.node[:]
    model.graph.node.extend(reversed(kept))
    initializers = [
        value for value in model.graph.initializer if value.name in required
    ]
    del model.graph.initializer[:]
    model.graph.initializer.extend(initializers)
    for value, dimensions in (
        (model.graph.input[0], [1, 3, height, width]),
        (model.graph.output[0], [1, 3, height * 2, width * 2]),
    ):
        for dimension, size in zip(value.type.tensor_type.shape.dim, dimensions):
            dimension.ClearField("dim_param")
            dimension.dim_value = size
    del model.graph.value_info[:]
    model = onnx.shape_inference.infer_shapes(model, data_prop=True)
    onnx.checker.check_model(model)
    return model


NATIVE_VALIDATOR = r"""
import Foundation
import CoreML
let package = URL(fileURLWithPath: CommandLine.arguments[1])
let width = Int(CommandLine.arguments[2])!
let height = Int(CommandLine.arguments[3])!
let compiled = try MLModel.compileModel(at: package)
defer { try? FileManager.default.removeItem(at: compiled) }
let configuration = MLModelConfiguration()
configuration.computeUnits = .all
configuration.allowLowPrecisionAccumulationOnGPU = false
let model = try MLModel(contentsOf: compiled, configuration: configuration)
let inputShape = [1, 3, height, width]
let outputShape = [1, 48, height / 2, width / 2]
func validate(_ descriptions: [String: MLFeatureDescription], _ name: String, _ shape: [Int]) throws {
    guard descriptions.count == 1, let constraint = descriptions[name]?.multiArrayConstraint,
          constraint.dataType == .float16, constraint.shape.map({ $0.intValue }) == shape else {
        throw NSError(domain: "AnimeJaNai", code: 1,
            userInfo: [NSLocalizedDescriptionKey: "Unexpected native Core ML I/O: \(descriptions)"])
    }
}
try validate(model.modelDescription.inputDescriptionsByName, "input", inputShape)
try validate(model.modelDescription.outputDescriptionsByName, "output", outputShape)
let input = try MLMultiArray(shape: inputShape.map(NSNumber.init), dataType: .float16)
let data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[4]))
guard data.count == input.count * 2 else { fatalError("Invalid input size") }
data.withUnsafeBytes { p in _ = memcpy(input.dataPointer, p.baseAddress!, p.count) }
let features = try MLDictionaryFeatureProvider(dictionary: ["input": MLFeatureValue(multiArray: input)])
let prediction = try model.prediction(from: features)
guard let output = prediction.featureValue(for: "output")?.multiArrayValue,
      output.dataType == .float16, output.shape.map({ $0.intValue }) == outputShape,
      output.strides.map({ $0.intValue }) == [12 * height * width, height * width / 4, width / 2, 1] else {
    fatalError("Unexpected native output layout")
}
try Data(bytes: output.dataPointer, count: output.count * 2)
    .write(to: URL(fileURLWithPath: CommandLine.arguments[5]))
print("Native Core ML package verified: \(package.lastPathComponent)")
"""


def build_native_validator(work: Path) -> Path:
    source = work / "validate_coreml.swift"
    executable = work / "validate_coreml"
    source.write_text(NATIVE_VALIDATOR, encoding="utf-8")
    subprocess.run(
        [
            "xcrun",
            "swiftc",
            "-target",
            "arm64-apple-macos15.0",
            "-module-cache-path",
            str(work / "swift-cache"),
            str(source),
            "-o",
            str(executable),
        ],
        check=True,
    )
    return executable


def export_package(
    derived: Path,
    package: Path,
    width: int,
    height: int,
    work: Path,
    validator: Path,
    convolutions: int,
) -> dict:
    import numpy as np
    import onnxruntime as ort

    cache = work / "ort-cache" / sha256(derived)
    options = ort.SessionOptions()
    options.intra_op_num_threads = 2
    options.add_session_config_entry("session.disable_cpu_ep_fallback", "1")
    provider = {
        "ModelFormat": "MLProgram",
        "RequireStaticInputShapes": "1",
        "MLComputeUnits": "ALL",
        "ModelCacheDirectory": str(cache),
    }
    session = ort.InferenceSession(
        str(derived),
        sess_options=options,
        providers=[("CoreMLExecutionProvider", provider)],
    )
    session.disable_fallback()
    if "CoreMLExecutionProvider" not in session.get_providers():
        raise ValueError("Core ML provider was not initialized")
    manifests = list(cache.rglob("Manifest.json"))
    if len(manifests) != 1:
        raise ValueError("Expected the complete graph in one Core ML package")
    cached = manifests[0].parent
    package.mkdir()
    shutil.copy2(cached / "Manifest.json", package / "Manifest.json")
    for value in (cached / "Data").rglob("*"):
        if value.is_symlink():
            raise ValueError("Core ML cache contains a symlink")
    shutil.copytree(cached / "Data", package / "Data")
    metadata = json.loads((package / "Manifest.json").read_text(encoding="utf-8"))
    for entry in metadata["itemInfoEntries"].values():
        if not safe_path(package / "Data", entry["path"]).exists():
            raise ValueError("Incomplete Core ML package")
    root_model = metadata["itemInfoEntries"][metadata["rootModelIdentifier"]]
    specification = safe_path(package / "Data", root_model["path"]).read_bytes()
    # The pinned exporter writes Core ML spec 9 / CoreML8 (macOS 15). A
    # validator compiled with a lower deployment target cannot downgrade it.
    if not specification.startswith(b"\x08\x09") or b"CoreML8" not in specification:
        raise ValueError(
            "Core ML exporter specification changed; recheck deployment target"
        )

    # Retain the original ORT session as the numerical reference. Only the
    # standalone package is changed; learned operators and blob bytes remain
    # identical, and native validation below exercises the changed package.
    from coreml_native_rearrange import rewrite_package

    rewrite_package(package, width, height, convolutions)

    frame = (
        np.random.default_rng(12345)
        .random((1, 3, height, width), dtype=np.float32)
        .astype(np.float16)
    )
    expected = session.run(["output"], {"input": frame})[0]
    if (
        expected.shape != (1, 3, height * 2, width * 2)
        or not np.isfinite(expected).all()
    ):
        raise ValueError("Invalid converter output")
    input_path, output_path = work / "native-input.bin", work / "native-output.bin"
    frame.tofile(input_path)
    subprocess.run(
        [
            str(validator),
            str(package),
            str(width),
            str(height),
            str(input_path),
            str(output_path),
        ],
        check=True,
    )
    actual = np.fromfile(output_path, dtype=np.float16)
    if actual.size != expected.size:
        raise ValueError("Native Core ML output has the wrong size")
    # Reconstruct the exact Metal CRD indexing before comparing with ONNX.
    actual = (
        actual.reshape(1, 3, 4, 4, height // 2, width // 2)
        .transpose(0, 1, 4, 2, 5, 3)
        .reshape(expected.shape)
    )
    difference = np.abs(actual.astype(np.float32) - expected.astype(np.float32))
    if not np.isfinite(actual).all() or not np.allclose(
        actual, expected, rtol=1e-3, atol=1e-3
    ):
        raise ValueError("Native Core ML package differs from its converter output")
    input_path.unlink()
    output_path.unlink()
    return {
        "nativeCoreML": True,
        "nativePixelRearrange": True,
        "maximumAbsoluteDifference": float(difference.max()),
    }


def file_records(root: Path, names: list[str]) -> list[dict]:
    result = []
    for name in sorted(names):
        asset = safe_path(root, name)
        if asset.is_symlink() or not asset.is_file():
            raise ValueError(f"Expected a regular model asset: {asset}")
        result.append(
            {"path": name, "bytes": asset.stat().st_size, "sha256": sha256(asset)}
        )
    return result


def verify_prepared(output: Path, lock: dict) -> dict:
    entries = locked_entries(lock)
    manifest = json.loads((output / "manifest.json").read_text(encoding="utf-8"))
    if (
        manifest.get("schemaVersion") != 1
        or manifest.get("conversionVersion") not in (LEGACY_VERSION, CONVERSION_VERSION)
    ):
        raise ValueError("Prepared model schema or conversion version differs")
    if manifest.get("minimumMacOS") != MINIMUM_MACOS:
        raise ValueError("Unexpected Core ML deployment requirement")
    if manifest.get("tools") != TOOL_VERSIONS:
        raise ValueError("Prepared model converter versions differ")
    models = manifest["models"]
    expected = {(slot, w, h) for slot in SLOTS.values() for w, h in RESOLUTIONS}
    if (
        len(models) != 4
        or {(m["slot"], m["width"], m["height"]) for m in models} != expected
    ):
        raise ValueError("All four locked model variants must be present")
    common = manifest["files"]
    if len(common) != len(COMMON_FILES) or {record["path"] for record in common} != set(
        COMMON_FILES
    ):
        raise ValueError("Incomplete shared license and notice file list")
    listed = {"manifest.json"}
    for record in common:
        checked_file(safe_path(output, record["path"]), record)
        listed.add(record["path"])
    for model in models:
        identifier = next(name for name, slot in SLOTS.items() if slot == model["slot"])
        expected_path = f"{identifier}-{model['width']}x{model['height']}.mlpackage"
        if (
            model["modelPath"] != expected_path
            or model["sourceSha256"] != entries[identifier]["sha256"]
        ):
            raise ValueError("Prepared model source or path differs")
        if (
            model.get("specificationVersion") != 9
            or model.get("id") != identifier
            or (model.get("outputWidth"), model.get("outputHeight"))
            != (model["width"] * 2, model["height"] * 2)
        ):
            raise ValueError("Unexpected model specification or output dimensions")
        if model.get("validation", {}).get("nativeCoreML") is not True:
            raise ValueError("Model was not validated with native Core ML")
        if model.get("validation", {}).get("nativePixelRearrange") is not True:
            raise ValueError("Model was not validated with native pixel rearrangements")
        if (
            model["inputName"],
            model["outputName"],
            model["dataType"],
            model["layout"],
        ) != ("input", "output", "float16", "NCHW"):
            raise ValueError("Unexpected prepared model I/O contract")
        package = safe_path(output, model["modelPath"])
        actual = {
            p.relative_to(output).as_posix() for p in package.rglob("*") if p.is_file()
        }
        records = model["files"]
        if (
            len({r["path"] for r in records}) != len(records)
            or {r["path"] for r in records} != actual
        ):
            raise ValueError("Incomplete prepared package file list")
        if not (package / "Manifest.json").is_file():
            raise ValueError("Core ML package manifest is missing")
        for record in records:
            checked_file(safe_path(output, record["path"]), record)
            listed.add(record["path"])
    present = {
        p.relative_to(output).as_posix() for p in output.rglob("*") if p.is_file()
    }
    if any(p.is_symlink() for p in output.rglob("*")) or present != listed:
        raise ValueError("Unlisted files or symlinks in prepared model directory")
    return manifest


def prepare(lock_path: Path, output: Path, work: Path, cache: Path) -> None:
    import onnx
    import onnxruntime as ort

    if platform.system() != "Darwin" or platform.machine() != "arm64":
        raise ValueError("Core ML preparation requires an Apple Silicon Mac")
    if int(platform.mac_ver()[0].split(".")[0]) < 15:
        raise ValueError("The exported CoreML8 models require macOS 15 or later")
    for name, version in TOOL_VERSIONS.items():
        if importlib.metadata.version(name) != version:
            raise ValueError(
                f"Install {name}=={version} from requirements-macos-animejanai.txt"
            )
    if "CoreMLExecutionProvider" not in ort.get_available_providers():
        raise ValueError("Installed ONNX Runtime has no Core ML provider")
    lock = json.loads(lock_path.read_text(encoding="utf-8"))
    entries = locked_entries(lock)
    if output.exists():
        if verify_prepared(output, lock)["conversionVersion"] != CONVERSION_VERSION:
            raise ValueError(
                "Existing v2 models still support playback. Use a new --output-directory "
                "for Metal CRD4 models, or move the verified v2 directory aside."
            )
        print(f"Reusing verified Core ML models: {output}", flush=True)
        return
    work.mkdir(parents=True, exist_ok=True)
    output.parent.mkdir(parents=True, exist_ok=True)
    stage = output.with_name(output.name + "." + uuid.uuid4().hex + ".staging")
    stage.mkdir()
    try:
        validator = build_native_validator(work)
        license_path = download_locked(lock, entries["model-license"], cache)
        (stage / "licenses").mkdir()
        shutil.copy2(license_path, stage / COMMON_FILES[0])
        (stage / "NOTICE.txt").write_text(
            "AnimeJaNai Core ML models\n\n"
            "Source: " + lock["modelSource"] + "\n"
            "License: Creative Commons Attribution-NonCommercial-ShareAlike 4.0.\n"
            "See licenses/AnimeJaNai.txt.\n"
            "Changes: fixed RGB input dimensions and replaced PixelUnshuffle's\n"
            "six-dimensional reshape with equivalent four-dimensional reshapes\n"
            "for ONNX Runtime export, then used native MIL pixel_unshuffle(2)\n"
            "and moved CRD pixel_shuffle(4) to Metal, removing two identity slices.\n"
            "Learned weights are unchanged. Exported by ONNX Runtime 1.24.4;\n"
            "model protobuf rearranged using coremltools 9.0.\n",
            encoding="utf-8",
        )
        manifest = {
            "schemaVersion": 1,
            "conversionVersion": CONVERSION_VERSION,
            "minimumMacOS": MINIMUM_MACOS,
            "modelSource": lock["modelSource"],
            "tools": TOOL_VERSIONS,
            "python": platform.python_version(),
            "models": [],
            "files": file_records(stage, list(COMMON_FILES)),
        }
        for identifier, slot in SLOTS.items():
            original_path = download_locked(lock, entries[identifier], cache)
            original = onnx.load(original_path)
            for width, height in RESOLUTIONS:
                name = f"{identifier}-{width}x{height}"
                print(f"Preparing Core ML model: {name}", flush=True)
                derived = work / (name + ".onnx")
                onnx.save(rewrite_rank4(original, width, height), derived)
                package = stage / (name + ".mlpackage")
                validation = export_package(
                    derived,
                    package,
                    width,
                    height,
                    work,
                    validator,
                    23 if identifier == "performance" else 35,
                )
                files = [
                    p.relative_to(stage).as_posix()
                    for p in package.rglob("*")
                    if p.is_file()
                ]
                manifest["models"].append(
                    {
                        "id": identifier,
                        "slot": slot,
                        "width": width,
                        "height": height,
                        "outputWidth": width * 2,
                        "outputHeight": height * 2,
                        "inputName": "input",
                        "outputName": "output",
                        "dataType": "float16",
                        "layout": "NCHW",
                        "modelPath": package.name,
                        "specificationVersion": 9,
                        "sourceSha256": entries[identifier]["sha256"],
                        "derivedSha256": sha256(derived),
                        "validation": validation,
                        "files": file_records(stage, files),
                    }
                )
        (stage / "manifest.json").write_text(
            json.dumps(manifest, ensure_ascii=False, sort_keys=True, indent=2) + "\n",
            encoding="utf-8",
        )
        verify_prepared(stage, lock)
        stage.rename(output)
        print(f"Prepared four native Core ML packages: {output}", flush=True)
    finally:
        if stage.exists():
            shutil.rmtree(stage)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    base = REPOSITORY / ".dart_tool" / "macos_animejanai"
    parser.add_argument(
        "--lock-file",
        type=Path,
        default=REPOSITORY / "windows/playback/inference/dependencies.lock.json",
    )
    parser.add_argument("--output-directory", type=Path, default=base / "models")
    parser.add_argument("--work-directory", type=Path, default=base / "work")
    parser.add_argument("--cache-directory", type=Path, default=base / "downloads")
    parser.add_argument("--verify-only", action="store_true")
    args = parser.parse_args()
    try:
        if args.verify_only:
            verify_prepared(
                args.output_directory.resolve(),
                json.loads(args.lock_file.read_text(encoding="utf-8")),
            )
            print("All four Core ML packages passed checksum verification")
        else:
            prepare(
                args.lock_file.resolve(),
                args.output_directory.resolve(),
                args.work_directory.resolve(),
                args.cache_directory.resolve(),
            )
    except ImportError as error:
        parser.exit(
            1,
            "Install the conversion dependencies with Python 3.12: "
            "python -m pip install -r scripts/requirements-macos-animejanai.txt\n"
            f"Missing dependency: {error}\n",
        )
    except (ValueError, OSError, KeyError, subprocess.CalledProcessError) as error:
        parser.exit(1, f"AnimeJaNai model preparation failed: {error}\n")


if __name__ == "__main__":
    main()
