"""Translate the two macOS 1.2.1 custom operator definitions to CPU ONNX."""
from collections import Counter
import onnx
from onnx import helper as h, TensorProto as T

APPLE = "ru.audio2txt.apple"


def portable_graph(source, expected):
    # Parse only the 2 MB graph descriptions in the release. All external
    # tensors (including original byte offsets) stay in the downloaded models.
    model = onnx.load_model_from_string(source)
    graph = model.graph
    nodes = []
    replaced = Counter()
    for old in graph.node:
        if old.domain != APPLE:
            nodes.append(old)
            continue
        op = old.op_type
        replaced[op] += 1
        prefix = f"windows_{op}_{replaced[op]}"
        def step(kind, *inputs, name, **options):
            result = prefix + "_" + name
            nodes.append(h.make_node(kind, inputs, [result], name=result, **options))
            return result
        def shape(name, *dims):
            key = prefix + "_" + name
            graph.initializer.append(h.make_tensor(key, T.INT64, [len(dims)], dims))
            return key
        if op == "AttentionMatMul":
            # Q/K and attention/V are paired rank-four tensors [B,H,M,K]
            # and [B,H,K,N]. Standard batched MatMul is the same operation.
            a, b = old.input
        elif op == "WeightOnlyLinear":
            # WeightOnlyLinear.hpp subtracts the uint8 zero point and scales
            # constant weights. Activations remain FP32 through the projection.
            a, w, scale, zero = old.input
            b = step("DequantizeLinear", w, scale, zero, name="weight")
        elif op == "Linear8":
            # NemotronLinear.hpp groups each output row in blocks of 32.
            # Unpack using one (zero, scale) pair per block and transpose the
            # resulting [N,K] weight just as cblas_sgemm(..., Trans, ...) does.
            a, w, scale, zero = old.input
            attrs = {item.name: item.i for item in old.attribute}
            block, width = attrs["block_size"], attrs["K"]
            groups = shape("groups", -1, block)
            flat = shape("flat", -1)
            packed = step("Reshape", w, groups, name="packed")
            scales = step("Reshape", scale, flat, name="scales")
            zeros = step("Reshape", zero, flat, name="zeros")
            expanded = step("DequantizeLinear", packed, scales, zeros, axis=0, name="expanded")
            weight = step("Reshape", expanded, shape("rows", -1, width), name="rows_fp32")
            b = step("Transpose", weight, perm=[1, 0], name="transposed")
        else:
            raise ValueError(f"Unknown operator {op}")
        nodes.append(h.make_node("MatMul", [a, b], old.output, name=old.name))

    if replaced != expected:
        raise ValueError(f"Unexpected operator set: {replaced}")
    del graph.node[:]
    graph.node.extend(nodes)
    model.opset_import.remove(next(item for item in model.opset_import if item.domain == APPLE))
    return model.SerializeToString(deterministic=True)


def build_graphs(inputs, target):
    base = "macos/NativeInference/graphs/"
    target.mkdir(parents=True, exist_ok=True)
    (target / "gigaam.onnx").write_bytes(portable_graph(
        inputs[base + "gigaam-weight-only.onnx"], {"WeightOnlyLinear": 136}))
    (target / "nemotron.onnx").write_bytes(portable_graph(
        inputs[base + "nemotron-apple.onnx"], {"Linear8": 127, "AttentionMatMul": 62}))
