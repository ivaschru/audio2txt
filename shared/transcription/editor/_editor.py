"""Адаптер к ONNX Runtime, уже поставляемому с Sherpa на компьютере и Android.

В iOS модуль с тем же именем регистрирует нативный мост. Здесь работаем
с одной сессией на последовательной очереди диктовки, без PyTorch и без
загрузки второго экземпляра ONNX Runtime другой версии.
"""
import ctypes as c
import os
from pathlib import Path
import sys
import threading

P = c.c_void_p
Size = c.c_size_t
Int = c.c_int
Name = c.c_char_p
PathArg = c.c_wchar_p if sys.platform == "win32" else Name
Function = getattr(c, "WINFUNCTYPE", c.CFUNCTYPE)
lock = threading.Lock()
network = None
model_path = None


def library():
    if hasattr(sys, "getandroidapilevel"):
        return c.CDLL("libonnxruntime.so")
    import sherpa_onnx
    root = Path(sherpa_onnx.__file__).parent / "lib"
    filename = {"darwin": "libonnxruntime.dylib", "win32": "onnxruntime.dll"}.get(sys.platform, "libonnxruntime.so")
    return c.CDLL(str(root / filename))


class Session:
    def __init__(self):
        self.lib = library()
        # Порядок указателей в публичной таблице OrtApi стабилен для запрошенной
        # версии. Номера сверены по offsetof(OrtApi, имя) / sizeof(void*) в
        # onnxruntime_c_api.h из 1.24.4. ABI 17 содержит все используемые функции.
        self.lib.OrtGetApiBase.restype = c.POINTER(P)
        api = Function(c.POINTER(P), c.c_uint32)(self.lib.OrtGetApiBase()[0])(17)
        if not api:
            raise RuntimeError("ONNX Runtime API 17 unavailable")
        def bind(slot, *args, result=P):
            return Function(result, *args)(api[slot])
        self.release = bind(96, P, result=None)
        self.release_info = bind(99, P, result=None)
        self.release_status = bind(93, P, result=None)
        self.close_session = bind(95, P, result=None)
        self.close_env = bind(92, P, result=None)
        self.close_memory = bind(94, P, result=None)
        self.tensor = bind(49, P, P, Size, P, Size, Int, P)
        self.evaluate = bind(9, P, P, P, P, Size, P, Size, P)
        self.shape = bind(65, P, P)
        self.count = bind(64, P, P)
        self.data = bind(51, P, P)
        self.env, self.model, self.memory = P(), P(), P()
        options = P()
        try:
            self.check(bind(3, Int, Name, P)(3, b"Audio2TXT", c.byref(self.env)))
            self.check(bind(10, P)(c.byref(options)))
            self.check(bind(24, P, Int)(options, 2))
            self.check(bind(19, P)(options))
            self.check(bind(130, P, Name, Name)(options, b"session.intra_op.allow_spinning", b"0"))
            # Путь задаёт клиент. Каталог с данными не попадает в sys.path,
            # код редактора по-прежнему берём только из приложения.
            path = model_path
            self.check(bind(7, P, PathArg, P, P)(self.env, path if sys.platform == "win32"
                       else os.fsencode(path), options, c.byref(self.model)))
            self.check(bind(69, Int, Int, P)(1, 0, c.byref(self.memory)))
        except Exception:
            self.close()
            raise
        finally:
            if options:
                bind(100, P, result=None)(options)

    def close(self):
        if self.model:
            self.close_session(self.model)
        if self.memory:
            self.close_memory(self.memory)
        if self.env:
            self.close_env(self.env)

    def check(self, status):
        if status:
            self.release_status(status)
            raise RuntimeError("Editor inference failed")

    def read(self, tensor):
        info, size, ptr = P(), Size(), P()
        self.check(self.shape(tensor, c.byref(info)))
        try:
            self.check(self.count(info, c.byref(size)))
            self.check(self.data(tensor, c.byref(ptr)))
            # Все три выхода модели имеют тип float32. Копируем до ReleaseValue.
            return c.string_at(ptr, size.value * c.sizeof(c.c_float))
        finally:
            self.release_info(info)

    def infer(self, ids, loc, left, aux):
        names = (Name * 4)(b"ids", b"loc", b"left", b"aux")
        heads = (Name * 3)(b"kind", b"edge", b"upper")
        inputs, outputs = (P * 4)(), (P * 3)()
        # ORT заимствует память array до завершения Run. Ссылки на исходные
        # массивы живут до выхода из функции, в том числе при исключении.
        try:
            for i, row in enumerate((ids, loc, left, aux)):
                dims = [1, len(row)] if i < 3 else [1, len(loc), len(aux) // len(loc)]
                shape = (c.c_int64 * len(dims))(*dims)
                self.check(self.tensor(self.memory, row.buffer_info()[0], len(row) * row.itemsize,
                                       shape, len(shape), 7 if i < 3 else 1,
                                       c.byref(inputs, i * c.sizeof(P))))
            self.check(self.evaluate(self.model, None, names, inputs, 4, heads, 3, outputs))
            return tuple(self.read(t) for t in outputs)
        finally:
            for value in (*inputs, *outputs):
                if value:
                    self.release(value)


def run(*args):
    global network
    with lock:
        if network is None:
            network = Session()
        return network.infer(*args)


def unload():
    global network
    with lock:
        if network is not None:
            network.close()
            network = None
