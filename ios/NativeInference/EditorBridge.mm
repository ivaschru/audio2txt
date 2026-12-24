#define PY_SSIZE_T_CLEAN
#include <Python.h>
#import "EditorBridge.h"
#include <onnxruntime_cxx_api.h>
#include <memory>
#include <vector>

// Swift вызывает эти функции на одной последовательной очереди. Сама GCD
// может менять потоки между заданиями, поэтому GIL получаем на каждый вызов.
namespace {
std::unique_ptr<Ort::Session> model;
// Расширение и основное приложение читают один подписанный пакет.
NSString *appRoot() {
    NSURL *root = NSBundle.mainBundle.bundleURL;
    if ([root.pathExtension isEqualToString:@"appex"])
        root = root.URLByDeletingLastPathComponent.URLByDeletingLastPathComponent;
    return root.path;
}
NSData *weights = nil;
NSString *modelFile = nil;
PyObject *editor = nullptr;

Ort::Session &session() {
    static Ort::Env env(ORT_LOGGING_LEVEL_ERROR, "Audio2TXT");
    if (!model) {
        Ort::SessionOptions options;
        options.SetIntraOpNumThreads(2);
        // Не держим максимальную арену между фрагментами длинной фразы.
        options.DisableCpuMemArena();
        options.AddConfigEntry("session.intra_op.allow_spinning", "0");
        // В расширении особенно важен расход памяти. ORT читает неизменяемые
        // начальные тензоры прямо из отображённого файла. Держим его до reset.
        options.AddConfigEntry("session.load_model_format", "ORT");
        options.AddConfigEntry("session.use_ort_model_bytes_directly", "1");
        options.AddConfigEntry("session.use_ort_model_bytes_for_initializers", "1");
        options.SetGraphOptimizationLevel(GraphOptimizationLevel::ORT_DISABLE_ALL);
        weights = [NSData dataWithContentsOfFile:modelFile options:NSDataReadingMappedAlways error:nil];
        if (!weights) throw std::runtime_error("Editor unavailable");
        model = std::make_unique<Ort::Session>(env, weights.bytes, weights.length, options);
    }
    return *model;
}

// Буферы array из Python живут до возврата из Run. ONNX Runtime только
// читает их, а logits копируем перед уничтожением выходных Ort::Value.
struct Buffers {
    Py_buffer items[4]{};
    ~Buffers() { for (auto &item: items) if (item.obj) PyBuffer_Release(&item); }
};

PyObject *runNetwork(PyObject *, PyObject *args) {
    Buffers inputs;
    auto &b = inputs.items;
    if (!PyArg_ParseTuple(args, "y*y*y*y*", &b[0], &b[1], &b[2], &b[3])) {
        // При ошибке разбора PyArg_ParseTuple сам освободил взятые буферы.
        for (auto &item: b) item.obj = nullptr;
        return nullptr;
    }
    try {
        auto cpu = Ort::MemoryInfo::CreateCpu(OrtArenaAllocator, OrtMemTypeDefault);
        std::vector<Ort::Value> tensors;
        for (int i = 0; i < 3; ++i) {
            int64_t shape[] = {1, int64_t(b[i].len / sizeof(int64_t))};
            tensors.push_back(Ort::Value::CreateTensor<int64_t>(
                cpu, static_cast<int64_t *>(b[i].buf), shape[1], shape, 2));
        }
        int64_t words = b[1].len / sizeof(int64_t);
        int64_t aux[] = {1, words, int64_t(b[3].len / sizeof(float)) / words};
        tensors.push_back(Ort::Value::CreateTensor<float>(
            cpu, static_cast<float *>(b[3].buf), words * aux[2], aux, 3));
        const char *names[] = {"ids", "loc", "left", "aux"};
        const char *heads[] = {"kind", "edge", "upper"};
        auto output = session().Run(Ort::RunOptions{nullptr}, names, tensors.data(), 4, heads, 3);
        auto size = [&](int i) -> Py_ssize_t {
            return output[i].GetTensorTypeAndShapeInfo().GetElementCount() * sizeof(float);
        };
        return Py_BuildValue("(y#y#y#)", output[0].GetTensorData<float>(), size(0),
            output[1].GetTensorData<float>(), size(1), output[2].GetTensorData<float>(), size(2));
    } catch (const std::exception &) {
        return PyErr_Format(PyExc_RuntimeError, "Editor inference failed");
    }
}

PyObject *module() {
    static PyMethodDef methods[] = {
        {"run", runNetwork, METH_VARARGS, nullptr}, {nullptr, nullptr, 0, nullptr}
    };
    static PyModuleDef def = {PyModuleDef_HEAD_INIT, "_editor", nullptr, -1, methods};
    return PyModule_Create(&def);
}

bool initialize() {
    if (PyImport_AppendInittab("_editor", module) < 0) return false;
    PyPreConfig pre;
    PyPreConfig_InitIsolatedConfig(&pre);
    pre.utf8_mode = 1;
    if (PyStatus_Exception(Py_PreInitialize(&pre))) return false;
    // Модули доступны исключительно из подписанного пакета. Диктовка
    // передаётся аргументом функции, никогда не исполняется как код.
    PyConfig config;
    PyConfig_InitIsolatedConfig(&config);
    config.site_import = 0;
    config.write_bytecode = 0;
    config.module_search_paths_set = 1;
    NSString *root = appRoot();
    PyStatus status = PyConfig_SetBytesString(&config, &config.home, root.fileSystemRepresentation);
    // Указатели .fwork разрешаются относительно sys.executable. В расширении
    // они тоже ведут в Frameworks родительского пакета, не в каталог .appex.
    if (!PyStatus_Exception(status))
        status = PyConfig_SetBytesString(&config, &config.executable,
            [root stringByAppendingPathComponent:@"Audio2TXT"].fileSystemRepresentation);
    for (NSString *name in @[@"stdlib", @"extensions", @"Editor"]) {
        if (PyStatus_Exception(status)) break;
        wchar_t *path = Py_DecodeLocale([root stringByAppendingPathComponent:name].fileSystemRepresentation, nullptr);
        if (!path) { PyConfig_Clear(&config); return false; }
        status = PyWideStringList_Append(&config.module_search_paths, path);
        PyMem_RawFree(path);
    }
    if (!PyStatus_Exception(status)) status = Py_InitializeFromConfig(&config);
    PyConfig_Clear(&config);
    if (PyStatus_Exception(status)) return false;
    PyEval_SaveThread();
    return true;
}
}

NSString *FormatVoice(NSString *raw, NSString *file) {
    // Только данные берём из общего контейнера. Пути импорта Python
    // остаются внутри подписанного приложения и не зависят от загрузки.
    modelFile = file;
    static bool initialized = initialize();
    if (!initialized) return nil;
    auto gil = PyGILState_Ensure();
    if (!editor) {
        PyObject *mod = PyImport_ImportModule("voice_editor");
        PyObject *cls = mod ? PyObject_GetAttrString(mod, "Editor") : nullptr;
        if (cls) editor = PyObject_CallNoArgs(cls);
        Py_XDECREF(cls);
        Py_XDECREF(mod);
    }
    NSString *formatted = nil;
    if (editor) {
        PyObject *arg = PyUnicode_FromStringAndSize(raw.UTF8String, [raw lengthOfBytesUsingEncoding:NSUTF8StringEncoding]);
        PyObject *result = arg ? PyObject_CallOneArg(editor, arg) : nullptr;
        if (result) {
            Py_ssize_t count = 0;
            const char *bytes = PyUnicode_AsUTF8AndSize(result, &count);
            if (bytes && count) formatted = [[NSString alloc] initWithBytes:bytes length:count encoding:NSUTF8StringEncoding];
        }
        Py_XDECREF(result);
        Py_XDECREF(arg);
    }
    // В обычном режиме исключения с фрагментами текста в лог не попадают.
    if (PyErr_Occurred()) PyErr_Clear();
    PyGILState_Release(gil);
    return formatted;
}

void ReleaseFormatter() {
    model.reset();
    weights = nil;
    modelFile = nil;
}
