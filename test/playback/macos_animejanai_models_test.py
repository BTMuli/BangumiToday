"""Functional checks for the locked model transformation; no native/UI tests.

Run with the Python environment from scripts/requirements-macos-animejanai.txt:
    python -m unittest discover -s test/playback -p macos_animejanai_models_test.py
"""

from __future__ import annotations

import importlib.util
import json
import tempfile
import unittest
from pathlib import Path

import numpy as np
import onnx
from coremltools.proto import FeatureTypes_pb2, MIL_pb2, Model_pb2
from onnx import helper, numpy_helper
from onnx.reference import ReferenceEvaluator

ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location(
    "prepare_macos_animejanai", ROOT / "scripts/prepare_macos_animejanai.py"
)
prepare = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(prepare)
NATIVE_SPEC = importlib.util.spec_from_file_location(
    "coreml_native_rearrange", ROOT / "scripts/coreml_native_rearrange.py"
)
native = importlib.util.module_from_spec(NATIVE_SPEC)
NATIVE_SPEC.loader.exec_module(native)


def unshuffle_model(width=6, height=4):
    # Mirror the locked CRD unshuffle, then 1x1 Conv + x4 shuffle for net x2.
    def initializer(name, value):
        return numpy_helper.from_array(np.asarray(value, dtype=np.int64), name)

    weights = np.zeros((48, 12, 1, 1), dtype=np.float16)
    for channel in range(48):
        weights[channel, channel % 12, 0, 0] = 1
    nodes = [
        helper.make_node(
            "Pad",
            ["input", "/Reshape_1_output_0"],
            ["/Pad_output_0"],
            name="/Pad",
            mode="reflect",
        ),
        helper.make_node(
            "Reshape",
            ["/Pad_output_0", "/conv_1/conv_1.0/Concat_output_0"],
            ["u0"],
            name=prepare.CHAIN_NAMES[0],
            allowzero=0,
        ),
        helper.make_node(
            "Transpose",
            ["u0"],
            ["u1"],
            name=prepare.CHAIN_NAMES[1],
            perm=[0, 1, 3, 5, 2, 4],
        ),
        helper.make_node(
            "Reshape",
            ["u1", "final_shape"],
            ["u2"],
            name=prepare.CHAIN_NAMES[2],
            allowzero=0,
        ),
        helper.make_node(
            "Conv",
            ["u2", "learned_weights"],
            ["learned"],
            name="learned",
            kernel_shape=[1, 1],
        ),
        helper.make_node(
            "DepthToSpace",
            ["learned"],
            ["output"],
            name="shuffle",
            blocksize=4,
            mode="CRD",
        ),
    ]
    graph = helper.make_graph(
        nodes,
        "regression",
        [
            helper.make_tensor_value_info(
                "input", onnx.TensorProto.FLOAT16, [1, 3, height, width]
            )
        ],
        [
            helper.make_tensor_value_info(
                "output", onnx.TensorProto.FLOAT16, [1, 3, height * 2, width * 2]
            )
        ],
        initializer=[
            initializer("/Reshape_1_output_0", [0] * 8),
            initializer(
                "/conv_1/conv_1.0/Concat_output_0",
                [1, 3, height // 2, 2, width // 2, 2],
            ),
            initializer("final_shape", [1, 12, height // 2, width // 2]),
            numpy_helper.from_array(weights, "learned_weights"),
        ],
    )
    return helper.make_model(graph, opset_imports=[helper.make_opsetid("", 18)])


def mil_model(width=6, height=4, convolutions=23):
    """A tiny fixed MIL graph with the exporter's exact rearrangement pattern."""
    model = Model_pb2.Model(specificationVersion=9)
    model.mlProgram.version = 1
    function = model.mlProgram.functions["main"]
    function.opset = "CoreML8"
    block = function.block_specializations["CoreML8"]
    block.outputs.append("output")

    def tensor(value, shape, dtype=MIL_pb2.FLOAT16):
        value.type.tensorType.dataType = dtype
        value.type.tensorType.rank = len(shape)
        for size in shape:
            value.type.tensorType.dimensions.add().constant.size = size

    tensor(function.inputs.add(name="input"), [1, 3, height, width])
    for features, name, shape in (
        (model.description.input, "input", [1, 3, height, width]),
        (model.description.output, "output", [1, 3, height * 2, width * 2]),
    ):
        feature = features.add(name=name)
        feature.type.multiArrayType.dataType = FeatureTypes_pb2.ArrayFeatureType.FLOAT16
        feature.type.multiArrayType.shape.extend(shape)

    def constant(name, values, boolean=False, blob_shape=None):
        op = block.operations.add(type="const")
        value = op.attributes["val"]
        if blob_shape is not None:
            tensor(op.outputs.add(name=name), blob_shape)
            value.type.CopyFrom(op.outputs[0].type)
            value.blobFileValue.fileName = "@model_path/weights/weight.bin"
            value.blobFileValue.offset = 64 if name == "learned_weights" else 128
        else:
            dtype = MIL_pb2.BOOL if boolean else MIL_pb2.INT32
            tensor(op.outputs.add(name=name), [len(values)], dtype)
            value.type.CopyFrom(op.outputs[0].type)
            target = value.immediateValue.tensor
            (target.bools if boolean else target.ints).values.extend(values)
        native._operation_name(op, name)
        return name

    def operation(kind, name, shape, inputs):
        op = block.operations.add(type=kind)
        tensor(op.outputs.add(name=name), shape)
        for key, value in inputs.items():
            op.inputs[key].arguments.add().name = value
        native._operation_name(op, name)
        return name

    h, w = height // 2, width // 2
    prior = "input"
    for index, (kind, name, shape, parameter) in enumerate(
        (
            ("reshape", "bt_macos_rank4_r0", [3, h, 2, width], [3, h, 2, width]),
            ("transpose", "bt_macos_rank4_t0", [3, 2, h, width], [0, 2, 1, 3]),
            ("reshape", "bt_macos_rank4_r1", [6, h, w, 2], [6, h, w, 2]),
            ("transpose", "bt_macos_rank4_t1", [6, 2, h, w], [0, 3, 1, 2]),
            (
                "reshape",
                "_conv_1_conv_1_0_Reshape_1_output_0",
                [1, 12, h, w],
                [1, 12, h, w],
            ),
        )
    ):
        key = "shape" if kind == "reshape" else "perm"
        parameter_name = constant(f"input_parameter_{index}", parameter)
        prior = operation(kind, name, shape, {"x": prior, key: parameter_name})
    constant("learned_weights", None, blob_shape=[12, 12, 1, 1])
    constant("head_weights", None, blob_shape=[48, 12, 1, 1])
    for index in range(convolutions):
        head = index == convolutions - 1
        prior = operation(
            "conv",
            "learned" if head else f"conv_{index}",
            [1, 48 if head else 12, h, w],
            {"x": prior, "weight": "head_weights" if head else "learned_weights"},
        )
    output_shape = [1, 3, height * 2, width * 2]
    for index, (kind, name, shape, parameter) in enumerate(
        (
            (
                "reshape",
                "_upsampler_DepthToSpacereshape1",
                [3, 4, 4, h, w],
                [3, 4, 4, h, w],
            ),
            (
                "transpose",
                "_upsampler_DepthToSpacetranspose",
                [3, h, 4, w, 4],
                [0, 3, 1, 4, 2],
            ),
            ("reshape", "_upsampler_DepthToSpace_output_0", output_shape, output_shape),
        )
    ):
        key = "shape" if kind == "reshape" else "perm"
        parameter_name = constant(f"output_parameter_{index}", parameter)
        prior = operation(kind, name, shape, {"x": prior, key: parameter_name})
    for index, name in enumerate(("_Slice_1_output_0", "output")):
        parameters = {
            key: constant(f"slice_{index}_{key}", values, boolean=key.endswith("mask"))
            for key, values in (
                ("begin", [0] * 4),
                ("end", output_shape),
                ("stride", [1] * 4),
                ("begin_mask", [False] * 4),
                ("end_mask", [False] * 4),
            )
        }
        prior = operation(
            "slice_by_index", name, output_shape, {"x": prior, **parameters}
        )
    return model


def evaluate_mil_rearrangements(model, input_frame, output_head):
    """CPU index evaluator: learned convolutions are supplied, never predicted."""
    values = {"input": input_frame, "learned": output_head}
    for op in (
        model.mlProgram.functions["main"].block_specializations["CoreML8"].operations
    ):
        name = op.outputs[0].name
        if op.type == "const":
            value = op.attributes["val"]
            if value.WhichOneof("value") == "blobFileValue":
                continue
            tensor = value.immediateValue.tensor
            kind = tensor.WhichOneof("value")
            values[name] = (
                int.from_bytes(tensor.bytes.values, "little")
                if kind == "bytes"
                else list(getattr(tensor, kind).values)
            )
            continue
        if op.type == "conv":
            continue
        x = values[native._input(op, "x")]
        if op.type == "reshape":
            result = x.reshape(values[native._input(op, "shape")])
        elif op.type == "transpose":
            result = x.transpose(values[native._input(op, "perm")])
        elif op.type == "slice_by_index":
            result = x[
                tuple(
                    slice(a, b, s)
                    for a, b, s in zip(
                        values[native._input(op, "begin")],
                        values[native._input(op, "end")],
                        values[native._input(op, "stride")],
                    )
                )
            ]
        elif op.type == "pixel_unshuffle":
            factor = values[native._input(op, "downscale_factor")]
            n, c, h, w = x.shape
            result = (
                x.reshape(n, c, h // factor, factor, w // factor, factor)
                .transpose(0, 1, 3, 5, 2, 4)
                .reshape(n, c * factor * factor, h // factor, w // factor)
            )
        elif op.type == "pixel_shuffle":
            factor = values[native._input(op, "upscale_factor")][0]
            n, c, h, w = x.shape
            result = (
                x.reshape(n, c // (factor * factor), factor, factor, h, w)
                .transpose(0, 1, 4, 2, 5, 3)
                .reshape(n, c // (factor * factor), h * factor, w * factor)
            )
        else:
            raise AssertionError(f"Unexpected test operator: {op.type}")
        values[name] = result
    return values["_conv_1_conv_1_0_Reshape_1_output_0"], values["output"]


class NativeRearrangementTest(unittest.TestCase):
    def test_exact_unshuffle_and_crd_shuffle_indices(self):
        for width, height, convolutions in ((6, 4, 23), (10, 6, 35)):
            original = mil_model(width, height, convolutions)
            before = native._serialized(original)
            converted = native.rewrite_specification(
                original, width, height, convolutions
            )
            frame = np.arange(3 * height * width).reshape(1, 3, height, width)
            head = np.arange(48 * height * width // 4).reshape(
                1, 48, height // 2, width // 2
            )
            old_input, old_output = evaluate_mil_rearrangements(original, frame, head)
            new_input, new_output = evaluate_mil_rearrangements(converted, frame, head)
            expected_input = np.empty_like(new_input)
            expected_output = np.empty_like(new_output)
            for c in range(3):
                for dy in range(2):
                    for dx in range(2):
                        expected_input[0, c * 4 + dy * 2 + dx] = frame[
                            0, c, dy::2, dx::2
                        ]
                for dy in range(4):
                    for dx in range(4):
                        expected_output[0, c, dy::4, dx::4] = head[
                            0, c * 16 + dy * 4 + dx
                        ]
            np.testing.assert_array_equal(old_input, expected_input)
            np.testing.assert_array_equal(new_input, expected_input)
            np.testing.assert_array_equal(old_output, expected_output)
            np.testing.assert_array_equal(new_output, expected_output)
            self.assertEqual(native._serialized(original), before)
            old_ops = (
                original.mlProgram.functions["main"]
                .block_specializations["CoreML8"]
                .operations
            )
            new_ops = (
                converted.mlProgram.functions["main"]
                .block_specializations["CoreML8"]
                .operations
            )
            for kind in ("conv",):
                self.assertEqual(
                    [native._serialized(op) for op in old_ops if op.type == kind],
                    [native._serialized(op) for op in new_ops if op.type == kind],
                )
            self.assertFalse(
                {"reshape", "transpose", "slice_by_index"} & {op.type for op in new_ops}
            )
            with self.assertRaisesRegex(ValueError, "already"):
                native.rewrite_specification(converted, width, height, convolutions)

    def test_rejects_changed_permutation_crop_or_shared_intermediate(self):
        for parameter, replacement in (
            ("input_parameter_1", [0, 3, 1, 2]),
            ("output_parameter_1", [0, 3, 4, 1, 2]),
            ("slice_0_begin", [0, 0, 1, 0]),
            ("slice_1_end", [1, 3, 7, 12]),
            ("slice_0_stride", [1, 1, 2, 1]),
        ):
            with self.subTest(parameter=parameter):
                model = mil_model()
                operations = (
                    model.mlProgram.functions["main"]
                    .block_specializations["CoreML8"]
                    .operations
                )
                op = next(op for op in operations if op.outputs[0].name == parameter)
                op.attributes["val"].immediateValue.tensor.ints.values[:] = replacement
                with self.assertRaises(ValueError):
                    native.rewrite_specification(model, 6, 4, 23)
        model = mil_model()
        operations = (
            model.mlProgram.functions["main"]
            .block_specializations["CoreML8"]
            .operations
        )
        branch = operations.add(type="relu")
        branch.inputs["x"].arguments.add().name = "bt_macos_rank4_r0"
        branch.outputs.add(name="branched").type.CopyFrom(operations[1].outputs[0].type)
        with self.assertRaisesRegex(ValueError, "branched"):
            native.rewrite_specification(model, 6, 4, 23)

    def test_package_preserves_weight_and_manifest_bytes(self):
        directory = ROOT / "temp/macos-animejanai-native-model-tests"
        directory.mkdir(parents=True, exist_ok=True)
        try:
            with tempfile.TemporaryDirectory(dir=directory) as value:
                package = Path(value)
                data = package / "Data/com.microsoft.OnnxRuntime"
                (data / "weights").mkdir(parents=True)
                weight = data / "weights/weight.bin"
                weight.write_bytes(bytes(range(256)) * 3)
                specification = data / "model.mlmodel"
                specification.write_bytes(native._serialized(mil_model()))
                manifest = package / "Manifest.json"
                manifest.write_text(
                    json.dumps(
                        {
                            "rootModelIdentifier": "model",
                            "itemInfoEntries": {
                                "model": {
                                    "path": "com.microsoft.OnnxRuntime/model.mlmodel"
                                }
                            },
                        }
                    ),
                    encoding="utf-8",
                )
                unchanged = {path: path.read_bytes() for path in (manifest, weight)}
                native.rewrite_package(package, 6, 4, 23)
                for path, expected in unchanged.items():
                    self.assertEqual(path.read_bytes(), expected)
                changed = Model_pb2.Model.FromString(specification.read_bytes())
                before = (
                    mil_model()
                    .mlProgram.functions["main"]
                    .block_specializations["CoreML8"]
                    .operations
                )
                after = (
                    changed.mlProgram.functions["main"]
                    .block_specializations["CoreML8"]
                    .operations
                )
                self.assertEqual(
                    [
                        native._serialized(op)
                        for op in before
                        if op.type == "const"
                        and op.attributes["val"].WhichOneof("value") == "blobFileValue"
                    ],
                    [
                        native._serialized(op)
                        for op in after
                        if op.type == "const"
                        and op.attributes["val"].WhichOneof("value") == "blobFileValue"
                    ],
                )
        finally:
            directory.rmdir()


class RankFourModelsTest(unittest.TestCase):
    def test_preserves_crd_channel_order_and_full_output(self):
        for width, height in ((6, 4), (10, 6), (4, 2)):
            with self.subTest(width=width, height=height):
                original = unshuffle_model(width, height)
                serialized = original.SerializeToString()
                converted = prepare.rewrite_rank4(original, width, height)
                frame = np.arange(3 * width * height, dtype=np.float16).reshape(
                    1, 3, height, width
                )
                expected = ReferenceEvaluator(original).run(None, {"input": frame})[0]
                actual = ReferenceEvaluator(converted).run(None, {"input": frame})[0]
                np.testing.assert_array_equal(actual, expected)
                self.assertEqual(original.SerializeToString(), serialized)
                self.assertNotIn("Pad", {node.op_type for node in converted.graph.node})
                for value in converted.graph.value_info:
                    self.assertLessEqual(len(value.type.tensor_type.shape.dim), 4)
                before = next(
                    value
                    for value in original.graph.initializer
                    if value.name == "learned_weights"
                )
                after = next(
                    value
                    for value in converted.graph.initializer
                    if value.name == "learned_weights"
                )
                self.assertEqual(before.SerializeToString(), after.SerializeToString())

    def test_rejects_odd_or_nonpositive_dimensions(self):
        for width, height in ((5, 4), (4, 3), (0, 4), (4, -2)):
            with self.assertRaises(ValueError):
                prepare.rewrite_rank4(unshuffle_model(), width, height)

    def test_rejects_changed_channel_order_or_shared_intermediate(self):
        changed = unshuffle_model()
        changed.graph.node[2].attribute[0].ints[:] = [0, 3, 5, 1, 2, 4]
        with self.assertRaisesRegex(ValueError, "permutation"):
            prepare.rewrite_rank4(changed, 6, 4)
        shared = unshuffle_model()
        shared.graph.node.append(
            helper.make_node("Identity", ["u0"], ["unexpected"], name="extra")
        )
        with self.assertRaisesRegex(ValueError, "consumers"):
            prepare.rewrite_rank4(shared, 6, 4)

    def test_rejects_changed_padding(self):
        changed = unshuffle_model()
        changed.graph.node[0].attribute[0].s = b"constant"
        with self.assertRaisesRegex(ValueError, "padding"):
            prepare.rewrite_rank4(changed, 6, 4)

    def test_asset_paths_and_checksums_fail_closed(self):
        directory = ROOT / "temp/macos-animejanai-model-tests"
        directory.mkdir(parents=True, exist_ok=True)
        try:
            with tempfile.TemporaryDirectory(dir=directory) as value:
                root = Path(value)
                for path in (
                    "../model",
                    "/model",
                    "a/../model",
                    "a\\model",
                    "a//model",
                ):
                    with self.assertRaises(ValueError):
                        prepare.safe_path(root, path)
                asset = root / "asset"
                asset.write_bytes(b"locked model")
                record = {
                    "bytes": asset.stat().st_size,
                    "sha256": prepare.sha256(asset),
                }
                prepare.checked_file(asset, record)
                asset.write_bytes(b"broken model")
                with self.assertRaisesRegex(ValueError, "checksum"):
                    prepare.checked_file(asset, record)
                (root / "escape").symlink_to(root.parent, target_is_directory=True)
                with self.assertRaises(ValueError):
                    prepare.safe_path(root, "escape/model")
        finally:
            directory.rmdir()

    def test_requires_all_variants_and_exact_package_file_lists(self):
        directory = ROOT / "temp/macos-animejanai-manifest-tests"
        directory.mkdir(parents=True, exist_ok=True)
        try:
            with tempfile.TemporaryDirectory(dir=directory) as value:
                root = Path(value)
                lock = {
                    "schemaVersion": 1,
                    "files": [
                        {"id": name, "source": name, "sha256": "a" * 64}
                        for name in (*prepare.SLOTS, "model-license")
                    ],
                }
                for common in prepare.COMMON_FILES:
                    path = root / common
                    path.parent.mkdir(exist_ok=True)
                    path.write_text("license fixture", encoding="utf-8")
                manifest = {
                    "schemaVersion": 1,
                    "conversionVersion": prepare.CONVERSION_VERSION,
                    "minimumMacOS": "15.0",
                    "tools": prepare.TOOL_VERSIONS,
                    "files": prepare.file_records(root, list(prepare.COMMON_FILES)),
                    "models": [],
                }
                for identifier, slot in prepare.SLOTS.items():
                    for width, height in prepare.RESOLUTIONS:
                        name = f"{identifier}-{width}x{height}.mlpackage"
                        package = root / name
                        package.mkdir()
                        (package / "Manifest.json").write_text("{}", encoding="utf-8")
                        manifest["models"].append(
                            {
                                "id": identifier,
                                "slot": slot,
                                "width": width,
                                "height": height,
                                "outputWidth": width * 2,
                                "outputHeight": height * 2,
                                "modelPath": name,
                                "sourceSha256": "a" * 64,
                                "specificationVersion": 9,
                                "inputName": "input",
                                "outputName": "output",
                                "dataType": "float16",
                                "layout": "NCHW",
                                "validation": {
                                    "nativeCoreML": True,
                                    "nativePixelRearrange": True,
                                },
                                "files": prepare.file_records(
                                    root, [name + "/Manifest.json"]
                                ),
                            }
                        )
                target = root / "manifest.json"
                target.write_text(json.dumps(manifest), encoding="utf-8")
                prepare.verify_prepared(root, lock)
                changed = json.loads(json.dumps(manifest))
                changed["models"].pop()
                target.write_text(json.dumps(changed), encoding="utf-8")
                with self.assertRaisesRegex(ValueError, "four"):
                    prepare.verify_prepared(root, lock)
                changed = json.loads(json.dumps(manifest))
                changed["models"][0]["files"] = changed["models"][1]["files"]
                target.write_text(json.dumps(changed), encoding="utf-8")
                with self.assertRaisesRegex(ValueError, "file list"):
                    prepare.verify_prepared(root, lock)
                changed = json.loads(json.dumps(manifest))
                changed["models"][0]["specificationVersion"] = 8
                target.write_text(json.dumps(changed), encoding="utf-8")
                with self.assertRaisesRegex(ValueError, "specification"):
                    prepare.verify_prepared(root, lock)
        finally:
            directory.rmdir()


if __name__ == "__main__":
    unittest.main()
