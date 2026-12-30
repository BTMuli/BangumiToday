"""Replace the locked AnimeJaNai MIL rearrangements without changing weights.

This is a conversion helper, not an application dependency. It accepts the
exporter's fixed FP16 NCHW graph only; a changed exporter must be reviewed.
No conversion, compilation, or prediction APIs from coremltools are used.
"""

from __future__ import annotations

from collections import Counter
import copy
import hashlib
import json
from pathlib import Path, PurePosixPath


def _require(condition: bool, message: str) -> None:
    if not condition:
        raise ValueError(message)


def _serialized(message) -> bytes:
    return message.SerializeToString(deterministic=True)


def _shape(value) -> list[int]:
    from coremltools.proto import MIL_pb2

    tensor = value.type.tensorType
    _require(tensor.dataType == MIL_pb2.FLOAT16, "Expected float16 MIL tensor")
    _require(tensor.rank == len(tensor.dimensions), "Inconsistent MIL tensor rank")
    result = []
    for dimension in tensor.dimensions:
        _require(
            dimension.WhichOneof("dimension") == "constant",
            "Expected fixed MIL tensor dimensions",
        )
        result.append(dimension.constant.size)
    return result


def _input(operation, key: str) -> str:
    _require(key in operation.inputs, f"Missing operator input: {key}")
    values = operation.inputs[key].arguments
    _require(
        len(values) == 1 and values[0].WhichOneof("binding") == "name",
        f"Expected one named operator input: {key}",
    )
    return values[0].name


def _bindings(operation):
    for value in operation.inputs.values():
        for binding in value.arguments:
            _require(binding.WhichOneof("binding") == "name", "Unexpected inline input")
            yield binding.name


def _operation_name(operation, name: str) -> None:
    from coremltools.proto import MIL_pb2

    value = operation.attributes["name"]
    value.type.tensorType.dataType = MIL_pb2.STRING
    value.immediateValue.tensor.strings.values.append(name)


def _pixel_operation(kind: str, input_name: str, output):
    from coremltools.proto import MIL_pb2

    unshuffle = kind == "pixel_unshuffle"
    factor_name = "bt_native_" + kind + "_factor"
    factor = MIL_pb2.Operation(type="const")
    value = factor.attributes["val"]
    value.type.tensorType.dataType = MIL_pb2.UINT32 if unshuffle else MIL_pb2.INT32
    if unshuffle:
        # MIL's UINT32 immediate is little-endian bytes, not an INT32 list.
        value.immediateValue.tensor.bytes.values = (2).to_bytes(4, "little")
    else:
        value.immediateValue.tensor.ints.values.append(4)
    factor.outputs.add(name=factor_name).type.CopyFrom(value.type)
    _operation_name(factor, factor_name)
    operation = MIL_pb2.Operation(type=kind)
    operation.inputs["x"].arguments.add().name = input_name
    key = "downscale_factor" if unshuffle else "upscale_factor"
    operation.inputs[key].arguments.add().name = factor_name
    operation.outputs.add().CopyFrom(output)
    _operation_name(operation, "bt_native_" + kind)
    return [factor, operation]


def rewrite_specification(model, width: int, height: int, convolutions: int):
    """Return a changed copy after checking the entire rearrangement contract.

    PixelUnshuffle uses channel c*4+dy*2+dx. The output PixelShuffle is
    CRD/PyTorch: Y[n,c,4h+dy,4w+dx] = Z[n,16c+4dy+dx,h,w]. With the
    input's downscale by two, the resulting model still enlarges by two.
    Small even dimensions are supported for pure functional regression tests;
    the preparation entry point selects only the four locked production variants.
    """
    from coremltools.proto import FeatureTypes_pb2, MIL_pb2

    _require(
        width > 0 and height > 0 and width % 2 == 0 and height % 2 == 0,
        "Expected positive even model dimensions",
    )
    _require(convolutions in (23, 35), "Unexpected locked convolution count")
    _require(
        model.specificationVersion == 9 and model.WhichOneof("Type") == "mlProgram",
        "Expected Core ML specification 9 MLProgram",
    )
    _require(set(model.mlProgram.functions) == {"main"}, "Unexpected model functions")
    original = model
    model = copy.deepcopy(original)
    function = model.mlProgram.functions["main"]
    _require(function.opset == "CoreML8", "Unexpected MIL opset")
    _require(
        set(function.block_specializations) == {"CoreML8"},
        "Unexpected specialized MIL blocks",
    )
    block = function.block_specializations["CoreML8"]
    _require(list(block.outputs) == ["output"], "Unexpected output binding")
    _require(
        len(function.inputs) == 1
        and function.inputs[0].name == "input"
        and _shape(function.inputs[0]) == [1, 3, height, width],
        "Unexpected model input shape or name",
    )
    for descriptions, name, expected in (
        (model.description.input, "input", [1, 3, height, width]),
        (model.description.output, "output", [1, 3, height * 2, width * 2]),
    ):
        _require(len(descriptions) == 1, "Unexpected feature arity")
        feature = descriptions[0]
        array = feature.type.multiArrayType
        _require(
            feature.name == name
            and feature.type.WhichOneof("Type") == "multiArrayType"
            and array.dataType == FeatureTypes_pb2.ArrayFeatureType.FLOAT16
            and list(array.shape) == expected
            and not array.HasField("shapeRange")
            and not array.HasField("enumeratedShapes"),
            "Unexpected fixed FP16 feature description",
        )
    operations = list(block.operations)
    _require(not any(op.blocks for op in operations), "Unexpected nested MIL graph")
    _require(
        Counter(op.type for op in operations)["conv"] == convolutions,
        "Unexpected locked convolution count",
    )
    producers = {}
    consumers = Counter()
    for op in operations:
        _require(len(op.outputs) == 1, "Expected single-output MIL operations")
        name = op.outputs[0].name
        _require(name not in producers, "Duplicate MIL tensor producer")
        producers[name] = op
        consumers.update(_bindings(op))
    _require(consumers["input"] == 1, "Input rearrangement is branched")
    _require("input" not in producers, "Input name also has an operator producer")
    _require(
        not any(name.startswith("bt_native_") for name in producers),
        "Model already contains native rearrangements",
    )

    def operation(name, kind, expected):
        _require(name in producers, f"Missing locked MIL tensor: {name}")
        op = producers[name]
        _require(op.type == kind, f"Unexpected operator for {name}")
        _require(set(op.attributes) == {"name"}, "Unexpected rearrangement attributes")
        _require(_shape(op.outputs[0]) == expected, f"Unexpected tensor shape: {name}")
        return op

    def constant(op, key):
        name = _input(op, key)
        _require(name in producers, f"Missing constant: {name}")
        node = producers[name]
        _require(node.type == "const", f"Expected constant parameter: {key}")
        value = node.attributes["val"]
        _require(
            value.WhichOneof("value") == "immediateValue", "Expected immediate constant"
        )
        tensor = value.immediateValue.tensor
        kind = tensor.WhichOneof("value")
        _require(kind in ("ints", "bools"), f"Unexpected constant encoding: {kind}")
        values = list(getattr(tensor, kind).values)
        expected_type = MIL_pb2.BOOL if kind == "bools" else MIL_pb2.INT32
        tensor_type = value.type.tensorType
        _require(
            tensor_type.dataType == expected_type
            and tensor_type.rank == 1
            and len(tensor_type.dimensions) == 1
            and tensor_type.dimensions[0].WhichOneof("dimension") == "constant"
            and tensor_type.dimensions[0].constant.size == len(values)
            and node.outputs[0].type == value.type,
            "Unexpected rearrangement constant type or dimensions",
        )
        return values

    h, w = height // 2, width // 2
    input_names = (
        "bt_macos_rank4_r0",
        "bt_macos_rank4_t0",
        "bt_macos_rank4_r1",
        "bt_macos_rank4_t1",
        "_conv_1_conv_1_0_Reshape_1_output_0",
    )
    input_shapes = (
        [3, h, 2, width],
        [3, 2, h, width],
        [6, h, w, 2],
        [6, 2, h, w],
        [1, 12, h, w],
    )
    chain_in = [
        operation(name, kind, expected)
        for name, kind, expected in zip(
            input_names,
            ("reshape", "transpose", "reshape", "transpose", "reshape"),
            input_shapes,
        )
    ]
    prior = "input"
    for op, name, expected in zip(chain_in, input_names, input_shapes):
        _require(_input(op, "x") == prior, "Broken input rearrangement chain")
        parameter = "shape" if op.type == "reshape" else "perm"
        _require(set(op.inputs) == {"x", parameter}, "Unexpected rearrangement inputs")
        if parameter == "shape":
            _require(constant(op, parameter) == expected, "Input reshape value changed")
        _require(consumers[name] == 1, "Input rearrangement is branched")
        prior = name
    _require(constant(chain_in[1], "perm") == [0, 2, 1, 3], "Input permutation changed")
    _require(constant(chain_in[3], "perm") == [0, 3, 1, 2], "Input permutation changed")

    output_shape = [1, 3, height * 2, width * 2]
    output_names = (
        "_upsampler_DepthToSpacereshape1",
        "_upsampler_DepthToSpacetranspose",
        "_upsampler_DepthToSpace_output_0",
        "_Slice_1_output_0",
        "output",
    )
    output_shapes = (
        [3, 4, 4, h, w],
        [3, h, 4, w, 4],
        output_shape,
        output_shape,
        output_shape,
    )
    chain_out = [
        operation(name, kind, expected)
        for name, kind, expected in zip(
            output_names,
            ("reshape", "transpose", "reshape", "slice_by_index", "slice_by_index"),
            output_shapes,
        )
    ]
    output_input = _input(chain_out[0], "x")
    operation(output_input, "conv", [1, 48, h, w])
    _require(consumers[output_input] == 1, "Output convolution is branched")
    prior = output_input
    for op, name in zip(chain_out, output_names):
        _require(_input(op, "x") == prior, "Broken output rearrangement chain")
        if name != "output":
            _require(consumers[name] == 1, "Output rearrangement is branched")
        prior = name
    for op in (chain_out[0], chain_out[2]):
        _require(set(op.inputs) == {"x", "shape"}, "Unexpected output reshape inputs")
    _require(
        set(chain_out[1].inputs) == {"x", "perm"}, "Unexpected output transpose inputs"
    )
    _require(
        constant(chain_out[0], "shape") == output_shapes[0], "Output pre-shape changed"
    )
    _require(
        constant(chain_out[1], "perm") == [0, 3, 1, 4, 2],
        "Output CRD permutation changed",
    )
    _require(
        constant(chain_out[2], "shape") == output_shape, "Output post-shape changed"
    )
    for op in chain_out[3:]:
        _require(
            set(op.inputs) == {"x", "begin", "end", "stride", "begin_mask", "end_mask"},
            "Unexpected output slice options",
        )
        _require(
            constant(op, "begin") == [0, 0, 0, 0]
            and constant(op, "end") == output_shape
            and constant(op, "stride") == [1, 1, 1, 1]
            and constant(op, "begin_mask") == [False] * 4
            and constant(op, "end_mask") == [False] * 4,
            "Output slice is not an identity",
        )

    replacement_in = _pixel_operation(
        "pixel_unshuffle", "input", chain_in[-1].outputs[0]
    )
    replacement_out = _pixel_operation(
        "pixel_shuffle", output_input, chain_out[-1].outputs[0]
    )
    removed = {op.outputs[0].name for op in chain_in + chain_out}
    candidate_constants = {
        _input(op, key)
        for op in chain_in + chain_out
        for key in op.inputs
        if key != "x"
    }
    converted = []
    for op in operations:
        if op is chain_in[0]:
            converted.extend(replacement_in)
        if op is chain_out[0]:
            converted.extend(replacement_out)
        if op.outputs[0].name not in removed:
            converted.append(op)
    still_used = {name for op in converted for name in _bindings(op)} | set(
        block.outputs
    )
    # Only obsolete shape/perm/slice constants may disappear. In particular,
    # do not use generic dead-code removal that could discard learned operators.
    converted = [
        op
        for op in converted
        if not (
            op.type == "const"
            and op.outputs[0].name in candidate_constants
            and op.outputs[0].name not in still_used
        )
    ]
    added = {op.outputs[0].name for op in replacement_in + replacement_out}
    for op in converted:
        if op.outputs[0].name not in added:
            _require(
                _serialized(op) == _serialized(producers[op.outputs[0].name]),
                "Surviving operation changed",
            )
    before_blobs = {
        op.outputs[0].name: _serialized(op)
        for op in operations
        if op.type == "const"
        and op.attributes["val"].WhichOneof("value") == "blobFileValue"
    }
    after_blobs = {
        op.outputs[0].name: _serialized(op)
        for op in converted
        if op.type == "const"
        and op.attributes["val"].WhichOneof("value") == "blobFileValue"
    }
    _require(before_blobs == after_blobs, "Learned blob constants changed")
    _require(
        [
            _serialized(op)
            for op in operations
            if op.type not in ("const", "reshape", "transpose", "slice_by_index")
        ]
        == [
            _serialized(op)
            for op in converted
            if op.type not in ("const", "pixel_unshuffle", "pixel_shuffle")
        ],
        "Learned operator sequence changed or unexpected rearrangement remains",
    )
    del block.operations[:]
    block.operations.extend(converted)
    _require(
        _serialized(model.description) == _serialized(original.description),
        "Feature description changed",
    )
    return model


def use_metal_output(converted, width: int, height: int) -> None:
    """Expose the verified CRD phases to the fused Metal color converter."""
    block = converted.mlProgram.functions["main"].block_specializations["CoreML8"]
    ops = block.operations
    conv, factor, shuffle = ops[-3:]
    _require(
        conv.type == "conv"
        and _shape(conv.outputs[0]) == [1, 48, height // 2, width // 2]
        and factor.type == "const"
        and list(factor.attributes["val"].immediateValue.tensor.ints.values) == [4]
        and shuffle.type == "pixel_shuffle"
        and _input(shuffle, "x") == conv.outputs[0].name
        and _input(shuffle, "upscale_factor") == factor.outputs[0].name
        and shuffle.outputs[0].name == "output",
        "Expected the terminal CRD shuffle",
    )
    del ops[-2:]
    # Keep the public feature name. Only its shape and the final SSA name change.
    ops[-1].outputs[0].name = "output"
    converted.description.output[0].type.multiArrayType.shape[:] = [
        1, 48, height // 2, width // 2
    ]


def rewrite_package(package: Path, width: int, height: int, convolutions: int) -> None:
    """Rewrite only the package's model protobuf; preserve every other byte."""
    from coremltools.proto import Model_pb2

    _require(not package.is_symlink(), "Core ML package is a symlink")
    files = [p for p in package.rglob("*") if p.is_file()]
    _require(
        not any(p.is_symlink() for p in package.rglob("*")),
        "Symlink in Core ML package",
    )
    manifest = json.loads((package / "Manifest.json").read_text(encoding="utf-8"))
    relative = manifest["itemInfoEntries"][manifest["rootModelIdentifier"]]["path"]
    path = PurePosixPath(relative)
    _require(
        relative == "/".join(path.parts)
        and not path.is_absolute()
        and bool(path.parts)
        and not any(p in (".", "..") for p in path.parts)
        and "\\" not in relative,
        "Unsafe Core ML model path",
    )
    specification = package / "Data" / Path(*path.parts)
    _require(
        specification.resolve().is_relative_to(package.resolve()),
        "Model path escapes package",
    )
    _require(specification in files, "Missing model specification")
    before = {
        p: hashlib.sha256(p.read_bytes()).digest() for p in files if p != specification
    }
    model = Model_pb2.Model()
    model.ParseFromString(specification.read_bytes())
    converted = rewrite_specification(model, width, height, convolutions)
    use_metal_output(converted, width, height)
    temporary = specification.with_name(specification.name + ".native-rearrange.tmp")
    _require(not temporary.exists(), "Unexpected pending rearrangement file")
    try:
        temporary.write_bytes(_serialized(converted))
        temporary.replace(specification)
    finally:
        temporary.unlink(missing_ok=True)
    after = {
        p: hashlib.sha256(p.read_bytes()).digest()
        for p in package.rglob("*")
        if p.is_file() and p != specification
    }
    _require(before == after, "Non-specification package content changed")
