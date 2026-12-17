#ifdef A2_APPLE_LINEAR
#include "WeightOnlyLinear.hpp"
#endif

#ifdef A2_APPLE_NEMOTRON
#include "NemotronLinear.hpp"
#endif
#import "Inference.h"
#include "SpeechHints.hpp"
#include <onnxruntime_cxx_api.h>
#include <string>
#include <memory>
#include <stdexcept>
#include <vector>
#include <cstdio>
#include <iostream>

namespace {
#ifdef A2_WEIGHT_ONLY
// ORT ищет внешние тензоры рядом с графом. Для каждого открытия берём
// собственный каталог, копируем только подписанное описание из приложения
// и создаём жёсткую ссылку на скачанный файл данных. После открытия ORT
// читает уже открытые файлы. Удаление временной ссылки не затронет кэш.
// Объект создаётся до вызова open, поэтому и при сбое копирования, и при
// исключении из конструктора сессии срабатывает тот же деструктор.
struct LocalGraph {
    NSURL *folder = nil;
    ~LocalGraph() {
        if (folder) [NSFileManager.defaultManager removeItemAtURL:folder error:nullptr];
    }
    std::string open(NSString *file, NSURL *weights) {
        NSFileManager *fm = NSFileManager.defaultManager;
        NSURL *temp = [fm.temporaryDirectory URLByAppendingPathComponent:NSUUID.UUID.UUIDString
                                                           isDirectory:YES];
        if (![fm createDirectoryAtURL:temp withIntermediateDirectories:NO attributes:nil error:nullptr])
            throw std::runtime_error("Не удалось создать каталог локальной модели.");
        folder = temp;
        NSURL *graph = [folder URLByAppendingPathComponent:file];
        NSURL *bundled = [NSBundle.mainBundle.resourceURL
            URLByAppendingPathComponent:[@"PortableEngine" stringByAppendingPathComponent:file]];
        if (![fm copyItemAtURL:bundled toURL:graph error:nullptr] ||
            ![fm linkItemAtURL:weights toURL:[folder URLByAppendingPathComponent:weights.lastPathComponent]
                         error:nullptr])
            throw std::runtime_error("Не удалось подключить локальные веса.");
        return std::string(graph.fileSystemRepresentation);
    }
};
#endif

// Sherpa owns the transducer weights. A fresh stream per block preserves
// the same decoder boundary as the WebAssembly implementation.
struct Speech {
    const SherpaOnnxOfflineRecognizer *model = nullptr;
    bool report = [NSProcessInfo.processInfo.environment[@"AUDIO2TXT_ENCODER_REPORT"] isEqualToString:@"1"];
#if defined(__arm64__) && defined(A2_APPLE_LINEAR)
    const SherpaOnnxOfflineRecognizer *accelerated = nullptr;
    audio2txt::CoreMLEncoder encoder;
    bool tryCoreML = audio2txt::CoreMLEncoder::available();
    bool recordingLease = false;
    bool selectedForRecording = false;
#endif
    ~Speech() {
        if (model) SherpaOnnxDestroyOfflineRecognizer(model);
#if defined(__arm64__) && defined(A2_APPLE_LINEAR)
        if (accelerated) SherpaOnnxDestroyOfflineRecognizer(accelerated);
        if (recordingLease) audio2txt::MetalSpeechCache::process().endRecording();
#endif
    }

    static const SherpaOnnxOfflineRecognizer *open(NSURL *root, NSString *hotwords, int threads,
                                                   NSURL *stub = nil) {
        SherpaOnnxOfflineRecognizerConfig c{};
        c.feat_config.sample_rate = 16000;
        c.feat_config.feature_dim = 64;
        // Sherpa reads the C strings inside CreateOfflineRecognizer.
        // Keep all four paths alive until that call has copied them,
        // independently of when ARC releases temporary file URLs.
        auto path = [root](NSString *name) {
            return std::string([root URLByAppendingPathComponent:name].fileSystemRepresentation);
        };
        // The signed bundle supplies the graph; the CPU path attaches its
        // existing quantized weights from the model cache.
#ifdef A2_WEIGHT_ONLY
        LocalGraph graph;
        const auto encoder = stub ? std::string(stub.fileSystemRepresentation) :
            graph.open(@"gigaam-weight-only.onnx", [root URLByAppendingPathComponent:@"encoder.int8.onnx"]);
#else
        const auto encoder = path(@"encoder.int8.onnx");
#endif
        const auto decoder = path(@"decoder.onnx");
        const auto joiner = path(@"joiner.onnx"), tokens = path(@"tokens.txt");
        c.model_config.transducer.encoder = encoder.c_str();
        c.model_config.transducer.decoder = decoder.c_str();
        c.model_config.transducer.joiner = joiner.c_str();
        c.model_config.tokens = tokens.c_str();
        c.model_config.model_type = "nemo_transducer";
        c.model_config.num_threads = threads;
        c.model_config.provider = "cpu";
        const auto model = audio2txt::createRecognizer(c, hotwords, @"Dictation");
        if (!model) throw std::runtime_error("Ошибка загрузки GigaAM.");
        return model;
    }

    static NSString *decode(const SherpaOnnxOfflineRecognizer *model, NSData *samples) {
        // Decoding a failed native model may throw before it produces
        // output. Release that stream before decoding the same block again.
        std::unique_ptr<const SherpaOnnxOfflineStream, decltype(&SherpaOnnxDestroyOfflineStream)>
            stream{SherpaOnnxCreateOfflineStream(model), SherpaOnnxDestroyOfflineStream};
        if (!stream) throw std::runtime_error("Ошибка потока GigaAM.");
        SherpaOnnxAcceptWaveformOffline(stream.get(), 16000, static_cast<const float *>(samples.bytes),
                                        int32_t(samples.length / sizeof(float)));
        SherpaOnnxDecodeOfflineStream(model, stream.get());
        const char *json = SherpaOnnxGetOfflineStreamResultAsJson(stream.get());
        NSString *result = json ? [NSString stringWithUTF8String:json] : nil;
        if (json) SherpaOnnxDestroyOfflineStreamResultJson(json);
        if (!result) throw std::runtime_error("Не удалось прочитать результат GigaAM.");
        return result;
    }

    void prepareRecording(uint64_t samples) {
#if defined(__arm64__) && defined(A2_APPLE_LINEAR)
        // A cold GPU launch swamped the savings on short files. Start the
        // warm-up for long recordings when the exact decoded duration is known.
        constexpr uint64_t longRecording = 30 * 16000;
        if (!tryCoreML || recordingLease || samples < longRecording || audio2txt::CoreMLEncoder::forced())
            return;
        recordingLease = true;
        audio2txt::MetalSpeechCache::process().beginRecording();
#endif
    }

    void prepareDictation() {
#if defined(__arm64__) && defined(A2_APPLE_LINEAR)
        if (tryCoreML && !audio2txt::CoreMLEncoder::forced())
            audio2txt::MetalSpeechCache::process().startDictation();
#endif
    }

    NSString *runCoreML(NSURL *root, NSData *samples, NSString *hotwords, int threads) {
#if defined(__arm64__) && defined(A2_APPLE_LINEAR)
        if (!tryCoreML) return nil;
        try {
            // The comparison harness may run the GPU deliberately cold. In
            // automatic mode a missing model set returns without waiting.
            if (!encoder.models && audio2txt::CoreMLEncoder::forced()) {
                encoder.models = audio2txt::CoreMLEncoder::loadModels(false);
                if (!encoder.models) tryCoreML = false;
            }
            if (!encoder.models) return nil;
            if (!accelerated) accelerated = open(root, hotwords, threads,
                [audio2txt::CoreMLEncoder::assets() URLByAppendingPathComponent:@"phrase-encoder.onnx"]);
            audio2txt::CoreMLCall call(encoder);
            encoder.predicted = false;
            NSString *result = decode(accelerated, samples);
            if (encoder.predicted) {
                if (report) std::fputs("GigaAM encoder: Metal\n", stderr);
                return result;
            }
        } catch (const std::exception &) {
            // Retry the original PCM block through the existing CPU engine.
        }
        encoder.models = {};
        tryCoreML = false;
#endif
        return nil;
    }

    NSString *runDictation(NSURL *root, NSData *samples, NSString *hotwords) {
#if defined(__arm64__) && defined(A2_APPLE_LINEAR)
        if (tryCoreML && !encoder.models && !audio2txt::CoreMLEncoder::forced())
            encoder.models = audio2txt::MetalSpeechCache::process().snapshot();
#endif
        return runCoreML(root, samples, hotwords, 1);
    }

    NSString *run(NSURL *root, NSData *samples, NSString *hotwords) {
#if defined(__arm64__) && defined(A2_APPLE_LINEAR)
        // Pin the decision before the first speech block. A late warm-up
        // can help the next recording without changing this job's decoder.
        if (!selectedForRecording) {
            selectedForRecording = true;
            if (recordingLease) encoder.models = audio2txt::MetalSpeechCache::process().snapshot();
        }
#endif
        if (NSString *result = runCoreML(root, samples, hotwords, 3)) return result;
        if (!model) model = open(root, hotwords, 3);
        if (report) std::fputs("GigaAM encoder: CPU\n", stderr);
        return decode(model, samples);
    }
};

// The native side never accepts a model path or graph from the page. Only
// these two ONNX signatures can be evaluated on a job's local, pinned files.
struct Models {
    Ort::Env env{ORT_LOGGING_LEVEL_ERROR,"audio2txt"};
#ifdef A2_APPLE_NEMOTRON
    audio2txt::NemotronDomain nemotron;
#endif
    std::unique_ptr<Ort::Session> diar, split;

    NSArray *run(NSURL *root, bool separate, NSArray *inputs) {
        const char *diarInput[] = {"input_features", "cached_embeds", "attention_mask"};
        const char *diarOutput[] = {"logits", "chunk_embeds", "silence_embeds"};
        const char *splitInput[] = {"mixture"}, *splitOutput[] = {"sources"};
        const size_t count = separate ? 1 : 3;
        if (inputs.count != count) throw std::runtime_error("Некорректный набор входных данных.");
        auto &session = separate ? split : diar;
        if (!session) {
            // Speaker history is carried by the common JS cache. The offline
            // graph and the separator run sequentially on this same queue.
            if (separate) diar.reset();
            NSString *name = separate ? @"convtasnet-da50e0f/convtasnet_16k.onnx"
                                      : @"nemotron-353b6f8/model_quantized.onnx";
            Ort::SessionOptions opts;
            opts.SetIntraOpNumThreads(separate ? 3 : 2);
            opts.AddConfigEntry("session.intra_op.allow_spinning", "0");
            NSURL *model = [root URLByAppendingPathComponent:name];
            std::string path(model.fileSystemRepresentation);
#ifdef A2_APPLE_NEMOTRON
            // Меняем только расчёт линейных слоёв Nemotron. Conv-TasNet
            // сохраняет свой исходный граф и набор операций ONNX Runtime.
            LocalGraph graph;
            if (!separate) {
                opts.Add(nemotron.domain);
                path = graph.open(@"nemotron-apple.onnx", [model.URLByDeletingLastPathComponent
                    URLByAppendingPathComponent:@"model_quantized.onnx_data"]);
            }
#endif
            session = std::make_unique<Ort::Session>(env, path.c_str(), opts);
        }
        Ort::AllocatorWithDefaultOptions allocator;
        std::vector<Ort::Value> values;
        for (size_t i = 0; i < count; ++i) {
            NSArray *shape = inputs[i][@"dims"];
            std::vector<int64_t> dims;
            for (NSNumber *d in shape) dims.push_back(d.longLongValue);
            NSData *data = [[NSData alloc] initWithBase64EncodedString:inputs[i][@"data"] options:0];
            // The ONNX allocator owns aligned storage, including the first
            // chunk's valid zero-row embedding cache. The count must agree
            // with the byte payload before it is copied into this tensor.
            auto type = i == 2 ? ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64 : ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT;
            auto tensor = Ort::Value::CreateTensor(allocator, dims.data(), dims.size(), type);
            size_t n = tensor.GetTensorTypeAndShapeInfo().GetElementCount();
            if (!data || n * (i == 2 ? 8 : 4) != data.length) throw std::runtime_error("Некорректная длина тензора.");
            if (data.length) memcpy(tensor.GetTensorMutableRawData(), data.bytes, data.length);
            values.push_back(std::move(tensor));
        }
        auto outputs = session->Run(Ort::RunOptions{nullptr}, separate ? splitInput : diarInput,
                                    values.data(), count, separate ? splitOutput : diarOutput, count);
        NSMutableArray *result = [NSMutableArray array];
        for (auto &v : outputs) {
            auto info = v.GetTensorTypeAndShapeInfo();
            NSMutableArray *shape = [NSMutableArray array];
            for (auto dimension : info.GetShape()) [shape addObject:@(dimension)];
            NSData *bytes = [NSData dataWithBytesNoCopy:v.GetTensorMutableRawData()
                                                length:info.GetElementCount()*sizeof(float) freeWhenDone:NO];
            [result addObject:@{@"dims":shape, @"data":[bytes base64EncodedStringWithOptions:0]}];
        }
        return result;
    }
};
}

@interface A2Inference : NSObject<WKScriptMessageHandlerWithReply> {
    @public
    NSURL *_root, *_page;
    dispatch_queue_t _speechQueue, _modelQueue;
    Speech _speech;
    NSString *_hotwords;
    std::unique_ptr<Models> _models;
}
@end

@implementation A2Inference
- (void)userContentController:(WKUserContentController *)controller
      didReceiveScriptMessage:(WKScriptMessage *)message
                 replyHandler:(void (^)(id, NSString *))reply {
    // Only the ephemeral loopback page opened for this job owns the bridge.
    // Work is serialized per model, but ASR and diarization can overlap.
    if (!message.frameInfo.mainFrame || ![message.frameInfo.request.URL isEqual:_page]) {
        reply(nil, @"Недоступная страница движка.");
        return;
    }
    NSDictionary *body = message.body;
    NSString *kind = body[@"kind"];
    BOOL asr = [kind isEqual:@"speech"];
    BOOL prepare = [kind isEqual:@"prepareSpeech"];
    dispatch_async(asr || prepare ? _speechQueue : _modelQueue, ^{
        @autoreleasepool {
            id value = nil;
            NSString *error = nil;
            try {
                if (prepare) {
                    self->_speech.prepareRecording([body[@"sampleCount"] unsignedLongLongValue]);
                    value = @YES;
                } else if (asr) {
                    NSData *pcm = [[NSData alloc] initWithBase64EncodedString:body[@"samples"] options:0];
                    if (!pcm.length || pcm.length % 4 || pcm.length > 22 * 16000 * sizeof(float))
                        throw std::runtime_error("Повреждён блок речи.");
                    value = self->_speech.run(self->_root, pcm, self->_hotwords);
                } else {
                    if (!self->_models) self->_models = std::make_unique<Models>();
                    value = self->_models->run(self->_root, [kind isEqual:@"separate"], body[@"inputs"]);
                }
            } catch (const std::exception &failure) {
                error = [NSString stringWithUTF8String:failure.what()];
            }
            dispatch_async(dispatch_get_main_queue(), ^{ reply(value, error); });
        }
    });
}
@end

// Связываем режим с фактически собранной библиотекой. Обычная сборка
// приложения не линкует этот модуль и остаётся без изменений.
bool Audio2TXTUsesSharedEncoder(void) {
#ifdef A2_WEIGHT_ONLY
    return true;
#else
    return false;
#endif
}

void Audio2TXTInstallInference(WKUserContentController *controller, NSURL *models, NSURL *page, NSString *hotwords) {
    A2Inference *engine = [A2Inference new];
    engine->_root = models;
    engine->_page = page;
    engine->_hotwords = hotwords;
    auto attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0);
    engine->_speechQueue = dispatch_queue_create("ru.audio2txt.gigaam", attr);
    engine->_modelQueue = dispatch_queue_create("ru.audio2txt.speakers", attr);
    [controller addScriptMessageHandlerWithReply:engine contentWorld:WKContentWorld.pageWorld name:@"inference"];
}

int Audio2TXTRunDictationEncoder(NSURL *models) {
#if defined(__arm64__) && defined(A2_APPLE_LINEAR)
    Speech speech;
    std::string line;
    // The first private pipe message carries dictionary hints as base64.
    // Keep the resident model until EOF, which uses the existing unload timer.
    if (!std::getline(std::cin, line)) return 0;
    NSData *dictionary = [[NSData alloc] initWithBase64EncodedString:
        [NSString stringWithUTF8String:line.c_str()] options:0];
    NSString *hotwords = [[NSString alloc] initWithData:dictionary encoding:NSUTF8StringEncoding];
    if (!hotwords) return 2;
    speech.prepareDictation();
    while (std::getline(std::cin, line)) {
        @autoreleasepool {
            NSData *pcm = [[NSData alloc] initWithBase64EncodedString:
                [NSString stringWithUTF8String:line.c_str()] options:0];
            if (!pcm.length || pcm.length % sizeof(float)) return 2;
            NSString *result = speech.runDictation(models, pcm, hotwords);
            // A whole-block retry uses the existing Python CPU recognizer.
            // The caller keeps its VAD, overlap and spelling state across it.
            if (!result) std::cout << "null" << std::endl;
            else {
                auto data = [result dataUsingEncoding:NSUTF8StringEncoding];
                std::cout << [data base64EncodedStringWithOptions:0].UTF8String << std::endl;
            }
        }
    }
    return 0;
#else
    return 2;
#endif
}
