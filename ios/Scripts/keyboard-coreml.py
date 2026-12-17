#!/usr/bin/env python3
"""Подготовка GigaAM Core ML для проверки Apple-движков, вне обычной сборки.

Запускать после bootstrap.sh в чистом временном каталоге. Каталог с весами
нужен только локально. Никакие веса и собранные .mlmodelc в Git не входят.
"""

import argparse
import hashlib
import subprocess
import sys
from pathlib import Path

import coremltools as ct
import numpy as np
import onnx
from coremltools.converters.mil import Builder as mb
from coremltools.converters.mil.mil import types
from onnx import helper as h
from onnx.numpy_helper import to_array

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("weights", type=Path)
parser.add_argument("--graph", type=Path, default=Path(__file__).resolve().parents[1]
                    / ".deps/PortableEngine/gigaam-weight-only.onnx")
parser.add_argument("--frames", type=int, choices=(256, 2200), default=256)
parser.add_argument("--precision", choices=("fp16", "fp32"), default="fp16")
args = parser.parse_args()
source = args.graph.resolve()
root = args.weights.resolve()


# Специализация привязана к топологии свёрток, именам тензоров и внешним
# весам конкретной ревизии. Новый энкодер нужно проверить до конвертации.
def verify(path, sha):
    with path.open("rb") as f:
        if hashlib.file_digest(f, "sha256").hexdigest() != sha:
            raise ValueError("Не та версия модели – " + str(path))


verify(source, "27f7d3d392ff5d6ec56e1489313fd39ce5b8cdfdd36c6deb0670270bcf0243e6")
verify(
    root / "encoder.int8.onnx",
    "0d46e94184d9894ccef618cb2a2f9cfe6579a5bb82bb3a8ee2a8f36ecc06154e",
)

# Сохраняем метаданные и публичный интерфейс энкодера для Sherpa.
# Файл содержит только переход на зарегистрированный в приложении оператор.
stub = onnx.load(source, load_external_data=False)
g = stub.graph
del g.initializer[:]
del g.node[:]
del g.value_info[:]
g.node.append(
    h.make_node(
        "PhraseEncoder",
        ["audio_signal", "length"],
        ["encoded", "encoded_len"],
        domain="ru.audio2txt.apple",
    )
)
onnx.checker.check_model(stub)
onnx.save(stub, "phrase-encoder.onnx")

# Возвращаем стандартные операции до фиксации размера. Деквантизация
# выполняется при сборке, iPhone получает готовые матрицы FP16.
model = onnx.load(source, load_external_data=False)
graph = model.graph
for i in graph.initializer:
    if i.external_data:
        onnx.external_data_helper.load_external_data_for_tensor(i, str(root))
        i.data_location = 0
        del i.external_data[:]
ops = []
for node in graph.node:
    if node.op_type == "WeightOnlyLinear":
        x, w, s, z = node.input
        ops.append(h.make_node("DequantizeLinear", [w, s, z], [w + "_fp"]))
        ops.append(h.make_node("MatMul", [x, w + "_fp"], node.output))
    else:
        ops.append(node)
del graph.node[:]
graph.node.extend(ops)

onnx.checker.check_model(model)
onnx.save(model, "linear.onnx")
del graph, model, ops

subprocess.run(
    [
        sys.executable,
        "-m",
        "onnxsim",
        "linear.onnx",
        "fixed.onnx",
        "0",
        "--overwrite-input-shape",
        f"audio_signal:1,64,{args.frames}",
        "length:1",
        "--no-large-tensor",
        "8MB",
    ],
    check=True,
    stdout=subprocess.DEVNULL,
)

m = onnx.load("fixed.onnx")


# Аргументы среза ONNX содержат INT64_MAX. В MIL индексы Int32,
# поэтому насыщаем их до преобразования, исключая переполнение.
def value(x):
    a = to_array(x)
    if a.dtype == np.int64:
        a = np.clip(a, -2147483647, 2147483647).astype(np.int32)
    if np.isneginf(a).any():
        a = np.maximum(a, -1e4)
    return a[()] if a.ndim == 0 else a


# Только операции именно этого GigaAM. Неизвестный узел приводит к
# остановке сборки. Условие маски внимания шире обоих значений Where –
# нужна форма условия. Обычный select двух скаляров теряет маску.
def op(n, p):
    a = {a.name: onnx.helper.get_attribute_value(a) for a in n.attribute}
    kind = n.op_type
    if kind == "Constant":
        return value(a["value"])
    x = p[0]
    if kind == "DequantizeLinear":
        return ((x.astype(np.float32) - p[2]) * p[1]).astype(np.float32)
    if kind == "Reshape":
        return mb.reshape(x=x, shape=p[1])
    if kind == "Unsqueeze":
        return mb.expand_dims(x=x, axes=p[1])
    if kind == "Cast":
        return mb.cast(x=x, dtype={1: "fp32", 7: "int32"}[a["to"]])
    if kind == "Concat":
        return mb.concat(values=p, axis=a["axis"])
    if kind == "Transpose":
        return mb.transpose(x=x, perm=a["perm"])
    if kind == "Softmax":
        return mb.softmax(x=x, axis=a["axis"])
    if kind == "IsNaN":
        return mb.not_equal(x=x, y=x)
    if kind == "Where" and isinstance(p[2], np.ndarray):
        return mb.mul(
            x=mb.cast(x=mb.logical_not(x=x), dtype="fp32"), y=np.float32(-10000)
        )
    if kind == "Where":
        return mb.select(cond=x, a=p[1], b=p[2])
    if kind == "Slice":
        axes = p[3] if len(p) > 3 else range(len(p[1]))
        steps = p[4] if len(p) > 4 else [1] * len(axes)
        start, end, stride = [0] * len(x.shape), list(x.shape), [1] * len(x.shape)
        for ax, l, r, s in zip(axes, p[1], p[2], steps):
            start[ax] = int(l)
            end[ax] = min(end[ax], int(r))
            stride[ax] = int(s)
        return mb.slice_by_index(x=x, begin=start, end=end, stride=stride)
    if kind == "Gather":
        return mb.gather(x=x, indices=p[1], axis=a["axis"])
    if kind == "Pad":
        return mb.pad(x=x, pad=np.array(p[1]).reshape((2, -1)).T.flatten())
    if kind == "Conv":
        return mb.conv(
            x=x,
            weight=p[1],
            bias=p[2],
            groups=a["group"],
            pad=a["pads"],
            pad_type="custom",
        )
    if kind == "Gemm":
        return mb.add(x=mb.matmul(x=x, y=p[1]), y=p[2])
    if kind == "Clip":
        return mb.maximum(x=x, y=p[1])
    if kind in ["ReduceSum", "ReduceMean"]:
        return (mb.reduce_sum if kind == "ReduceSum" else mb.reduce_mean)(
            x=x, axes=p[1] if len(p) > 1 else a["axes"], keep_dims=bool(a["keepdims"])
        )
    if kind in ["Sqrt", "Sigmoid", "Not"]:
        return getattr(mb, {"Not": "logical_not"}.get(kind, kind.lower()))(x=x)
    if kind == "Div":
        return (mb.floor_div if x.dtype == types.int32 else mb.real_div)(x=x, y=p[1])
    return getattr(mb, {"Or": "logical_or"}.get(kind, kind.lower()))(x=x, y=p[1])


# Монолитная программа превышает лимит компилятора ANE по числу
# процедур. Границы проходят между блоками сети. Тензор s637 нужен
# повторно после двух промежуточных блоков из-за остаточной связи.
parts = [
    ([-1, -2], [637]),
    ([637, -2], [917, 1005]),
    ([917, 1005, -2], [1281, 1369]),
    ([1281, 1369, 637, -2], [1647]),
    ([1647, -2], [0]),
]
# Имена тензоров стабильны для проверенного графа. Индексы узлов после
# onnxsim сдвигаются, когда меняется ширина окна. Имена интерфейса остаются
# совместимыми с iPhone, где они были выведены из индексов окна 256.
names = {
    -1: "audio_signal", -2: "length", 0: "encoded",
    637: "/encoder/Reshape_4_output_0",
    917: "/encoder/encoders.1/Add_2_output_0",
    1005: "/encoder/encoders.1/layers.3/norm/Mul_2_output_0",
    1281: "/encoder/encoders.1/Add_6_output_0",
    1369: "/encoder/encoders.1/layers.7/norm/Mul_2_output_0",
    1647: "/encoder/Reshape_6_output_0",
}
labels = {i: "s" + str(i) if i > 0 else name for i, name in names.items()}
indices = {n.output[0]: i for i, n in enumerate(m.graph.node)}
dimensions = {v.name: tuple(d.dim_value for d in v.type.tensor_type.shape.dim)
              for v in m.graph.value_info}
specs = {
    -1: mb.TensorSpec(shape=(1, 64, args.frames)),
    -2: mb.TensorSpec(shape=(1,), dtype=types.int32),
}
for k in (637, 917, 1005, 1281, 1369, 1647):
    specs[k] = mb.TensorSpec(shape=dimensions[names[k]])

convolutions = {}
for padding, output, stride, groups in (
    ("Pad", "Reshape_3", 1, 1),
    ("Pad_2", "Reshape_5", 2, 1),
    ("Pad_3", "Reshape_7", 2, 1),
    ("convnext/Pad", "convnext/Reshape_5", 1, 64),
):
    prefix = "/encoder/encoder_embed/"
    begin = indices[prefix + padding + "_output_0"]
    end = indices[prefix + output + "_output_0"]
    convolutions[end] = (begin, stride, groups)
convolution_nodes = {i for end, (begin, _, _) in convolutions.items() for i in range(begin, end)}


def convert_stage(number, inputs, outputs):
    needed = set()
    boundaries = {names[key] for key in inputs}

    def visit(i):
        if i in needed or m.graph.node[i].output[0] in boundaries:
            return
        assert i >= 0
        needed.add(i)
        for s in m.graph.node[i].input:
            if s in indices:
                visit(indices[s])

    for k in outputs:
        visit(indices[names[k]])

    def build(*args):
        v = {x.name: value(x) for x in m.graph.initializer}
        v.update({names[k]: x for k, x in zip(inputs, args)})
        for i, n in enumerate(m.graph.node):
            if i not in needed:
                continue
            # В ONNX эти свёртки разложены через im2col с тензором ранга 6.
            # В MIL доступны ранги до 5. Восстанавливаем ядра 3x3, шаги и
            # исходные асимметричные отступы. Последняя свёртка поканальная.
            if i in convolutions:
                begin, stride, groups = convolutions[i]
                pad = m.graph.node[begin]
                if groups == 64:
                    w = v[m.graph.node[i - 3].input[1]].reshape(64, 1, 3, 3)
                    b = v[m.graph.node[i - 1].input[1]].flatten()
                else:
                    _, weights, bias = m.graph.node[i - 3].input
                    w = v[weights].T.reshape(-1, v[pad.input[0]].shape[1], 3, 3)
                    b = v[bias]
                v[n.output[0]] = mb.conv(
                    x=v[pad.input[0]],
                    weight=w,
                    bias=b,
                    strides=[stride] * 2,
                    groups=groups,
                    pad_type="custom",
                    pad=v[pad.input[1]].reshape(2, 4).T[2:].flatten(),
                )
                continue
            if i in convolution_nodes:
                continue
            p = [v.get(k) for k in n.input]
            try:
                v[n.output[0]] = op(n, p)
            except Exception:
                print(
                    "Failed:",
                    i,
                    n.op_type,
                    [str(getattr(x, "shape", x)) for x in p],
                    n.output[0],
                )
                raise

        return tuple(mb.identity(x=v[names[k]], name=labels[k]) for k in outputs)

    # MIL берёт имена входных тензоров из сигнатуры функции.
    functions = [
        lambda audio_signal, length: build(audio_signal, length),
        lambda s637, length: build(s637, length),
        lambda s917, s1005, length: build(s917, s1005, length),
        lambda s1281, s1369, s637, length: build(s1281, s1369, s637, length),
        lambda s1647, length: build(s1647, length),
    ]
    program = mb.program(
        input_specs=[specs[k] for k in inputs], opset_version=ct.target.iOS17
    )(functions[number])
    print("converting", number, flush=True)
    # FP32 служит контролем при сравнении текста и таймкодов с CPU.
    precision = ct.precision.FLOAT32 if args.precision == "fp32" else ct.precision.FLOAT16
    model = ct.convert(
        program,
        convert_to="mlprogram",
        minimum_deployment_target=ct.target.iOS17,
        compute_precision=precision,
        skip_model_load=True,
    )
    model.save("Phrase" + str(number) + ".mlpackage")

    subprocess.run(
        ["xcrun", "coremlcompiler", "compile", f"Phrase{number}.mlpackage", "."],
        check=True,
    )


for number, (inputs, outputs) in enumerate(parts):
    convert_stage(number, inputs, outputs)
