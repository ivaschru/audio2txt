#pragma once
#import <CoreML/CoreML.h>
#include <onnxruntime_lite_custom_op.h>
#include <algorithm>

namespace audio2txt {
// Граф для диктовки состоит из одного синхронного оператора. Sherpa
// по-прежнему считает признаки, выполняет поиск с подсказками и собирает
// токены. Core ML получает ровно тот же вход акустической модели.
struct PhraseEncoder {
    NSArray<MLModel *> *stages;
    bool complete = false;

    bool predict(const float *features, int64_t stride, int64_t frames,
                 float *result, int64_t steps) {
        @autoreleasepool {
            // Для Neural Engine форма постоянна. Настоящая длина управляет
            // масками внимания, поэтому нули в хвосте не участвуют в тексте.
            MLMultiArray *signal = [[MLMultiArray alloc] initWithShape:@[@1, @64, @256]
                dataType:MLMultiArrayDataTypeFloat32 error:nullptr];
            MLMultiArray *length = [[MLMultiArray alloc] initWithShape:@[@1]
                dataType:MLMultiArrayDataTypeInt32 error:nullptr];
            if (!signal || !length) return false;
            length[0] = @(frames);
            float *p = static_cast<float *>(signal.dataPointer);
            for (int i = 0; i < 64; ++i) {
                std::copy_n(features + i * stride, frames, p);
                std::fill(p + frames, p + 256, 0.f);
                p += 256;
            }
            // Некоторые промежуточные значения используются и через
            // несколько слоёв. Храним их только до конца этой фразы.
            NSMutableDictionary *values = [@{@"audio_signal":signal, @"length":length} mutableCopy];
            for (MLModel *stage in stages) {
                MLDictionaryFeatureProvider *input = [[MLDictionaryFeatureProvider alloc]
                    initWithDictionary:values error:nullptr];
                id<MLFeatureProvider> output = [stage predictionFromFeatures:input error:nullptr];
                if (!output) return false;
                for (NSString *name in output.featureNames)
                    values[name] = [output featureValueForName:name];
            }
            MLFeatureValue *value = values[@"encoded"];
            MLMultiArray *encoded = value.multiArrayValue;
            if (!encoded) return false;
            // У MLMultiArray возможны отступы между каналами. Возвращаем
            // Sherpa только реальные шаги, без дополнения до 64 шагов.
            const auto *data = static_cast<const float *>(encoded.dataPointer);
            const auto row = encoded.strides[1].longLongValue;
            const auto col = encoded.strides[2].longLongValue;
            for (int i = 0; i < 768; ++i)
                for (int j = 0; j < steps; ++j)
                    result[i * steps + j] = data[i * row + j * col];
            return true;
        }
    }
};

// По умолчанию ORT выполняет граф последовательно на вызвавшем потоке.
// Устанавливаем указатель лишь на время DecodeOfflineStream. Если вызов
// не удался, Swift отправит исходную фразу в обычный нативный движок.
inline thread_local PhraseEncoder *activeEncoder = nullptr;
using Length = Ort::Custom::Tensor<int64_t>;
static void encodePhrase(const Ort::Custom::Tensor<float> &signal, const Length &length,
                         Ort::Custom::Tensor<float> &encoded, Length &encodedLength) {
    const int64_t frames = length.Data()[0];
    const int64_t steps = (frames + 3) / 4;
    auto *result = encoded.Allocate({1,768,steps});
    encodedLength.Allocate({1})[0] = steps;
    if (activeEncoder && frames <= 256 && activeEncoder->predict(
            signal.Data(), signal.Shape()[2], frames, result, steps)) {
        activeEncoder->complete = true;
    } else {
        // Не прерываем C API Sherpa исключением из стороннего оператора.
        // Этот результат целиком отбрасываем по флагу complete.
        std::fill_n(result, 768 * steps, 0.f);
    }
}
}
