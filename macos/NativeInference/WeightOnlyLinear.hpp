#pragma once

// В тестовой сборке Apple используем тот же граф с внешними весами.
// У 136 проекций меняется только реализация умножения двух матриц FP32.
// Запакованные коэффициенты и параметры DequantizeLinear передаются
// напрямую из исходного графа. Схема распаковки не меняется.
#define ACCELERATE_NEW_LAPACK
#include <Accelerate/Accelerate.h>
#include <onnxruntime_lite_custom_op.h>
#include <memory>
#include <numeric>
#include <stdexcept>
#include <string>
#include "CoreMLEncoder.hpp"

namespace audio2txt {
using Tensor = Ort::Custom::Tensor<float>;

static void linear(const Tensor &input, const Ort::Custom::Tensor<uint8_t> &weight,
                   const Tensor &scale, const Ort::Custom::Tensor<uint8_t> &zero, Tensor &output) {
    // Здесь только MatMul с постоянной правой матрицей [K,N]. Для каждого
    // пакета и кадра веса одни и те же. Объединяем ведущие оси в M без
    // копирования, результат сразу пишем в память выходного тензора ORT.
    // Динамическое внимание с разными весами по головам сюда не попадает.
    auto shape = input.Shape();
    const auto &matrix = weight.Shape();
    if (matrix.size() != 2 || shape.empty() || matrix[0] != shape.back())
        throw std::runtime_error("Несовместимые размеры проекции GigaAM.");
    const auto rows = std::accumulate(shape.begin(), shape.end() - 1, int64_t{1}, std::multiplies<int64_t>());
    const auto inner = matrix[0], columns = matrix[1];
    shape.back() = columns;
    float *result = output.Allocate(shape);
    if (!rows) return;
    // Если ORT сворачивает все DequantizeLinear при загрузке, в памяти
    // остаются разом все 136 распакованных матриц. Раскрываем только
    // текущую, не меняя порядок вычитания и умножения. Разность двух
    // uint8 представима в FP32 точно. Наибольшая матрица занимает 16 МиБ.
    const auto *packed = weight.Data();
    const int bias = zero.Data()[0];
    const float step = scale.Data()[0];
    const auto count = inner * columns;
    std::unique_ptr<float[]> expanded(new float[count]);
    for (int64_t i = 0; i < count; ++i)
        expanded[i] = static_cast<float>(static_cast<int>(packed[i]) - bias) * step;
    // Размер блока ограничен общим worker до 22 с. Все размеры матриц
    // зафиксированы в проверенном графе и представимы в BLAS int32.
    cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasNoTrans,
                static_cast<int>(rows), static_cast<int>(columns), static_cast<int>(inner),
                1.0f, input.Data(), static_cast<int>(inner), expanded.get(), static_cast<int>(columns),
                0.0f, result, static_cast<int>(columns));
}

struct LinearDomain {
    std::unique_ptr<Ort::Custom::OrtLiteCustomOp> op{
        Ort::Custom::CreateLiteCustomOp("WeightOnlyLinear", "CPUExecutionProvider", linear)
    };
    Ort::CustomOpDomain domain{"ru.audio2txt.apple"};
#if defined(__arm64__)
    std::unique_ptr<Ort::Custom::OrtLiteCustomOp> coreML{
        Ort::Custom::CreateLiteCustomOp("PhraseEncoder", "CPUExecutionProvider", encodeCoreML)
    };
#endif
    LinearDomain() {
        domain.Add(op.get());
#if defined(__arm64__)
        domain.Add(coreML.get());
#endif
    }
};
}  // namespace audio2txt

namespace sherpa_onnx {
struct ProviderConfig;

// Точка создания сессии из sherpa-onnx/csrc/session.h версии 1.12.40.
// Сборщик локализует исходную фабрику в рабочей копии библиотеки.
// Внешним символом остаётся эта реализация для тестового CPU-клиента
// с фиксированной версией Sherpa. Обычная сборка и веб-граф её не используют.
// Конфигурация числа потоков та же, что в исходной фабрике Sherpa.
// Домен должен жить дольше всех трёх сессий распознавателя и всех заданий.
Ort::SessionOptions GetSessionOptionsImpl(int32_t threads, const std::string &provider, const ProviderConfig *) {
    if (provider != "cpu") throw std::runtime_error("Сборка Accelerate использует CPU для GigaAM.");
    static audio2txt::LinearDomain projection;
    Ort::SessionOptions options;
    options.SetIntraOpNumThreads(threads);
#ifdef A2_APPLE_NEMOTRON
    // Два независимых прохода идут одновременно. Потоки GigaAM уступают
    // ядра разметке, пока между блоками нет работы для распознавания.
    options.AddConfigEntry("session.intra_op.allow_spinning", "0");
#endif
    options.SetInterOpNumThreads(threads);
    options.Add(projection.domain);
    return options;
}
}  // namespace sherpa_onnx
