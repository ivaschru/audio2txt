#pragma once

// Только для графа, подготовленного apple-nemotron.py. Используем те же
// заголовки Accelerate и ORT, что и для линейных слоёв GigaAM.
#include "WeightOnlyLinear.hpp"

namespace audio2txt {
using Bytes = Ort::Custom::Tensor<uint8_t>;

static void linear8(const Tensor &input, const Bytes &weight, const Tensor &scale,
                    const Bytes &zero, Tensor &output) {
    auto shape = input.Shape();
    const auto &w = weight.Shape();
    if (w.size() != 3 || w[2] != 32 || shape.empty() || shape.back() != w[1] * 32)
        throw std::runtime_error("Размер блока Nemotron не соответствует входу.");
    // Постоянная матрица хранится как [N, K/32, 32]. Распаковываем только
    // один слой и просим BLAS читать его с транспонированием. Все кадры
    // одного пакета используют эту же матрицу, без дополнительных копий.
    const int m = std::accumulate(shape.begin(), shape.end() - 1, 1, std::multiplies<int>());
    const int k = shape.back(), n = w[0];
    shape.back() = n;
    float *result = output.Allocate(shape);
    if (!m) return;
    std::unique_ptr<float[]> expanded(new float[k * n]);
    const uint8_t *src = weight.Data(), *bias = zero.Data();
    const float *factors = scale.Data();
    for (int group = 0; group < k * n / 32; ++group) {
        const int offset = 32 * group;
        for (int j = 0; j < 32; ++j) {
            expanded[offset + j] = float(int(src[offset + j]) - int(bias[group])) * factors[group];
        }
    }
    cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasTrans, m, n, k, 1,
                input.Data(), k, expanded.get(), k, 0, result, n);
}

static void attentionMatMul(const Tensor &a, const Tensor &b, Tensor &output) {
    auto x = a.Shape();
    const auto &y = b.Shape();
    // В отличие от постоянных весов, у каждой головы внимания своя
    // правая матрица. Первое и последующие окна имеют разную историю.
    // Длины берём из текущей пары [B,H,M,K] × [B,H,K,N] без broadcast.
    if (x.size() != 4 || y.size() != 4 || x[0] != y[0] || x[1] != y[1] || x[3] != y[2])
        throw std::runtime_error("Размеры матриц внимания Nemotron не совпадают.");
    const int m = x[2], k = x[3], n = y[3];
    x[3] = n;
    float *result = output.Allocate(x);
    for (int64_t h = 0; h < x[0] * x[1]; ++h) {
        cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasNoTrans, m, n, k, 1,
                    a.Data() + h * m * k, k, b.Data() + h * k * n, n, 0, result + h * m * n, n);
    }
}

// ORT заимствует операторы при создании сессии. Домен и реализации
// должны пережить все вызовы Run и уничтожение этой сессии.
struct NemotronDomain {
    std::unique_ptr<Ort::Custom::OrtLiteCustomOp> mul{
        Ort::Custom::CreateLiteCustomOp("Linear8", "CPUExecutionProvider", linear8)};
    std::unique_ptr<Ort::Custom::OrtLiteCustomOp> dot{
        Ort::Custom::CreateLiteCustomOp("AttentionMatMul", "CPUExecutionProvider", attentionMatMul)};
    Ort::CustomOpDomain domain{"ru.audio2txt.apple"};
    NemotronDomain() { domain.Add(mul.get()); domain.Add(dot.get()); }
};
}  // namespace audio2txt
