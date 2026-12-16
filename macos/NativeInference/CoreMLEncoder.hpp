#pragma once

#if defined(__arm64__)
#import <CoreML/CoreML.h>
#include <onnxruntime_lite_custom_op.h>
#include <algorithm>

namespace audio2txt {
// The stub passes Sherpa's own log-mel features to the same GigaAM
// encoder. Only the encoder changes. Sherpa still owns token search,
// timestamps, and the decoder and joiner state for every audio block.
struct CoreMLEncoder {
    NSArray<MLModel *> *stages = nil;
    int64_t capacity = 0;
    bool predicted = false;

    static NSURL *assets() {
        return [NSBundle.mainBundle.resourceURL URLByAppendingPathComponent:@"CoreML"];
    }

    static bool available() {
        // The comparison harness can force the exact production CPU path.
        return ![NSProcessInfo.processInfo.environment[@"AUDIO2TXT_ENCODER"] isEqualToString:@"cpu"] &&
            [NSFileManager.defaultManager fileExistsAtPath:
                [assets() URLByAppendingPathComponent:@"phrase-encoder.onnx"].path];
    }

    bool prepare(int64_t count) {
        // Keep one set of compiled models per recognizer. A short phrase
        // uses a smaller window so it does not pay for 22 seconds of attention.
        int64_t window = count <= 256 ? 256 : 2200;
        if (count <= 0 || count > window) return false;
        if (window == capacity) return stages != nil;
        stages = nil;
        capacity = window;
        MLModelConfiguration *config = [MLModelConfiguration new];
        config.computeUnits = MLComputeUnitsCPUAndNeuralEngine;
        NSURL *directory = [assets() URLByAppendingPathComponent:[@(window) stringValue]];
        NSMutableArray<MLModel *> *loaded = [NSMutableArray arrayWithCapacity:5];
        for (int i = 0; i < 5; i++) {
            NSURL *file = [directory URLByAppendingPathComponent:
                [NSString stringWithFormat:@"Phrase%d.mlmodelc", i]];
            MLModel *model = [MLModel modelWithContentsOfURL:file configuration:config error:nullptr];
            if (!model) return false;
            [loaded addObject:model];
        }
        stages = loaded;
        return true;
    }

    bool predict(const float *values, int64_t frames, int64_t stride, float *result, int64_t steps) {
        if (!prepare(frames)) return false;
        MLMultiArray *signal = [[MLMultiArray alloc] initWithShape:@[@1, @64, @(capacity)]
            dataType:MLMultiArrayDataTypeFloat32 error:nullptr];
        MLMultiArray *length = [[MLMultiArray alloc] initWithShape:@[@1]
            dataType:MLMultiArrayDataTypeInt32 error:nullptr];
        if (!signal || !length) return false;
        length[0] = @(frames);
        auto *samples = static_cast<float *>(signal.dataPointer);
        for (int channel = 0; channel < 64; channel++, samples += capacity) {
            std::copy_n(values + channel * stride, frames, samples);
            // The true length supplies the attention mask. Padding must
            // never create extra encoder steps or shift a token's time.
            std::fill(samples + frames, samples + capacity, 0.f);
        }
        NSMutableDictionary *features = [@{@"audio_signal":signal, @"length":length} mutableCopy];
        for (MLModel *stage in stages) {
            MLDictionaryFeatureProvider *input = [[MLDictionaryFeatureProvider alloc]
                initWithDictionary:features error:nullptr];
            id<MLFeatureProvider> output = input ? [stage predictionFromFeatures:input error:nullptr] : nil;
            if (!output) return false;
            for (NSString *key in output.featureNames) features[key] = [output featureValueForName:key];
        }
        MLMultiArray *encoded = [features[@"encoded"] multiArrayValue];
        if (!encoded || encoded.dataType != MLMultiArrayDataTypeFloat32 || encoded.shape.count != 3 ||
            encoded.shape[1].longLongValue != 768 || encoded.shape[2].longLongValue < steps) return false;
        const auto *data = static_cast<const float *>(encoded.dataPointer);
        const int64_t row = encoded.strides[1].longLongValue;
        const int64_t col = encoded.strides[2].longLongValue;
        for (int channel = 0; channel < 768; channel++)
            for (int64_t step = 0; step < steps; step++)
                result[channel * steps + step] = data[channel * row + step * col];
        return true;
    }
};

// ORT runs this single-op graph synchronously on the calling thread. No
// transport or other recording can borrow the active model on that thread.
inline thread_local CoreMLEncoder *activeCoreML = nullptr;
struct CoreMLCall {
    CoreMLEncoder *previous = activeCoreML;
    explicit CoreMLCall(CoreMLEncoder &encoder) { activeCoreML = &encoder; }
    ~CoreMLCall() { activeCoreML = previous; }
};
using EncoderLength = Ort::Custom::Tensor<int64_t>;
static void encodeCoreML(const Ort::Custom::Tensor<float> &signal, const EncoderLength &length,
                         Ort::Custom::Tensor<float> &encoded, EncoderLength &encodedLength) {
    const int64_t frames = length.Data()[0], steps = (frames + 3) / 4;
    auto *result = encoded.Allocate({1, 768, steps});
    encodedLength.Allocate({1})[0] = steps;
    if (activeCoreML && activeCoreML->predict(signal.Data(), frames, signal.Shape()[2], result, steps)) {
        activeCoreML->predicted = true;
        return;
    }
    // Sherpa must see a well-formed tensor even after a failed prediction.
    // The caller discards these results and decodes the original PCM on CPU.
    std::fill_n(result, 768 * steps, 0.f);
}
} // namespace audio2txt
#endif
