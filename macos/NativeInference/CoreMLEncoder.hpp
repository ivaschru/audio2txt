#pragma once

#if defined(__arm64__)
#import <CoreML/CoreML.h>
#include <onnxruntime_lite_custom_op.h>
#include <algorithm>
#include <exception>
#include <memory>
#include <mutex>
#include <vector>

namespace audio2txt {
// The stub passes Sherpa's own log-mel features to the same GigaAM
// encoder. Only the encoder changes. Sherpa still owns token search,
// timestamps, and the decoder and joiner state for every audio block.
struct CoreMLEncoder {
    static constexpr int64_t shortWindow = 256;
    static constexpr int64_t longWindow = 2200;
    using Stages = NSArray<MLModel *> *;
    struct ResidentModels {
        Stages shortStages = nil;
        Stages longStages = nil;
        std::mutex inference;
    };
    using ModelSet = std::shared_ptr<ResidentModels>;

    ModelSet models;
    bool predicted = false;

    static NSURL *assets() {
        return [NSBundle.mainBundle.resourceURL URLByAppendingPathComponent:@"CoreML"];
    }

    static bool available() {
        return ![NSProcessInfo.processInfo.environment[@"AUDIO2TXT_ENCODER"] isEqualToString:@"cpu"] &&
            [NSFileManager.defaultManager fileExistsAtPath:
                [assets() URLByAppendingPathComponent:@"phrase-encoder.onnx"].path];
    }

    static bool forced() {
        return [NSProcessInfo.processInfo.environment[@"AUDIO2TXT_ENCODER"] isEqualToString:@"metal"];
    }

    static Stages loadWindow(int64_t window) {
        MLModelConfiguration *config = [MLModelConfiguration new];
        config.computeUnits = MLComputeUnitsCPUAndGPU;
        NSURL *directory = [assets() URLByAppendingPathComponent:[@(window) stringValue]];
        NSMutableArray<MLModel *> *loaded = [NSMutableArray arrayWithCapacity:5];
        for (int i = 0; i < 5; i++) {
            NSURL *file = [directory URLByAppendingPathComponent:
                [NSString stringWithFormat:@"Phrase%d.mlmodelc", i]];
            MLModel *model = [MLModel modelWithContentsOfURL:file configuration:config error:nullptr];
            if (!model) return nil;
            [loaded addObject:model];
        }
        return loaded;
    }

    static ModelSet loadModels(bool warm);

    bool predict(const float *values, int64_t frames, int64_t stride, float *result, int64_t steps) {
        // Keep the model geometry from the parity runs. A window can change
        // between blocks without loading models or changing the job's backend.
        const int64_t capacity = frames <= shortWindow ? shortWindow : longWindow;
        if (!models || frames <= 0 || frames > capacity) return false;
        Stages stages = capacity == shortWindow ? models->shortStages : models->longStages;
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
        // Separate recordings have separate native queues. Serialize calls
        // to the same cached MLModel instances, including reading the output.
        std::lock_guard lock(models->inference);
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

inline CoreMLEncoder::ModelSet CoreMLEncoder::loadModels(bool warm) {
    CoreMLEncoder encoder{std::make_shared<ResidentModels>()};
    encoder.models->shortStages = loadWindow(shortWindow);
    if (!encoder.models->shortStages) return {};
    encoder.models->longStages = loadWindow(longWindow);
    if (!encoder.models->longStages) return {};
    if (!warm) return encoder.models;

    // Loading .mlmodelc alone leaves Metal pipeline compilation until the
    // first prediction. Run each shape on zeros before advertising readiness.
    for (int64_t window : {shortWindow, longWindow}) {
        std::vector<float> features(64 * window);
        const int64_t steps = window / 4;
        std::vector<float> result(768 * steps);
        if (!encoder.predict(features.data(), window, window, result.data(), steps)) return {};
    }
    return encoder.models;
}

class MetalSpeechCache {
    std::mutex mutex;
    dispatch_queue_t loader = dispatch_queue_create("ru.audio2txt.metal",
        dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
    CoreMLEncoder::ModelSet ready;
    bool requested = false;
    unsigned recordings = 0;
    uint64_t idleGeneration = 0;

    void startLocked() {
        if (requested) return;
        requested = true;
        dispatch_async(loader, ^{
            @autoreleasepool {
                CoreMLEncoder::ModelSet prepared;
                try {
                    prepared = CoreMLEncoder::loadModels(true);
                } catch (const std::exception &) {
                    // Failed optional warm-up leaves the CPU available.
                }
                std::lock_guard lock(mutex);
                ready = prepared;
            }
        });
    }

public:
    static MetalSpeechCache &process() {
        // The process owns the loader. A late dispatch callback must not
        // access a destroyed static during termination of a CLI or worker.
        static auto *cache = new MetalSpeechCache;
        return *cache;
    }

    void startDictation() {
        std::lock_guard lock(mutex);
        startLocked();
        // The dictation subprocess is reaped by the existing unload timer.
        // Its preferences therefore govern the CPU and Metal models alike.
    }

    void beginRecording() {
        std::lock_guard lock(mutex);
        ++recordings;
        startLocked();
    }

    void endRecording() {
        std::lock_guard lock(mutex);
        if (--recordings) return;
        const uint64_t generation = ++idleGeneration;
        // A later job can reuse the warmed encoder. Free it after a minute
        // without an eligible recording so two sets of weights do not
        // stay resident for the rest of the application's lifetime.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 60 * NSEC_PER_SEC), loader, ^{
            CoreMLEncoder::ModelSet expired;
            {
                std::lock_guard lock(mutex);
                if (!recordings && idleGeneration == generation) {
                    expired = ready;
                    ready = {};
                    requested = false;
                }
            }
            // Core ML can do expensive teardown when the last owner lets
            // go. Keep that work off the lock used to select a backend.
        });
    }

    CoreMLEncoder::ModelSet snapshot() {
        std::lock_guard lock(mutex);
        return ready;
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
