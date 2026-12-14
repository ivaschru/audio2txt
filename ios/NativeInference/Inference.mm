#ifdef A2_APPLE_LINEAR
#include "WeightOnlyLinear.hpp"
#endif

#ifdef A2_APPLE_NEMOTRON
#include "NemotronLinear.hpp"
#endif
#import "Inference.h"
#include "DictationVAD.hpp"
#include <sherpa-onnx/c-api/c-api.h>
#include <onnxruntime_cxx_api.h>
#include <string>
#include <memory>
#include <stdexcept>
#include <vector>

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
// the same greedy decoder boundary as the WebAssembly implementation.
struct Speech {
    const SherpaOnnxOfflineRecognizer *model = nullptr;
    ~Speech() { if (model) SherpaOnnxDestroyOfflineRecognizer(model); }
    NSString *run(NSURL *root, NSData *samples, NSString *hotwords) {
        if (!model) {
            SherpaOnnxOfflineRecognizerConfig c{};
            c.feat_config.sample_rate = 16000;
            c.feat_config.feature_dim = 64;
            // Sherpa reads the C strings inside CreateOfflineRecognizer.
            // Keep all four paths alive until that call has copied them,
            // independently of when ARC releases temporary file URLs.
            auto path = [root](NSString *name) {
                return std::string([root URLByAppendingPathComponent:name].fileSystemRepresentation);
            };
            // Кандидат 5 включает проверенный при сборке граф в подписанный
            // пакет. Оригинал остаётся в кэше для переносимого режима.
            // Обычные сборки не используют этот экспериментальный граф.
#ifdef A2_WEIGHT_ONLY
            LocalGraph graph;
            const auto encoder = graph.open(@"gigaam-weight-only.onnx",
                                            [root URLByAppendingPathComponent:@"encoder.int8.onnx"]);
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
            c.model_config.num_threads = 3;
            c.model_config.provider = "cpu";
            c.decoding_method = "greedy_search";
            // The speech queue owns this file through model construction,
            // even if Swift has cancelled the WebView job in the meantime.
            struct HintFile {
                NSURL *url = nil;
                ~HintFile() { if (url) [NSFileManager.defaultManager removeItemAtURL:url error:nullptr]; }
            } hints;
            std::string vocabulary, hintPath;
            if (hotwords.length) {
                NSURL *file = [NSBundle.mainBundle URLForResource:@"bpe" withExtension:@"vocab" subdirectory:@"PortableEngine"];
                if (!file) throw std::runtime_error("В сборке отсутствует словарь модели GigaAM.");
                vocabulary = file.fileSystemRepresentation;
                hints.url = [NSFileManager.defaultManager.temporaryDirectory
                    URLByAppendingPathComponent:NSUUID.UUID.UUIDString];
                if (![[hotwords stringByAppendingString:@"\n"] writeToURL:hints.url atomically:YES
                                                             encoding:NSUTF8StringEncoding error:nullptr])
                    throw std::runtime_error("Не удалось подготовить подсказки для диктовки.");
                hintPath = hints.url.fileSystemRepresentation;
                c.model_config.modeling_unit = "bpe";
                c.model_config.bpe_vocab = vocabulary.c_str();
                c.hotwords_file = hintPath.c_str();
                c.hotwords_score = 1.5;
                c.decoding_method = "modified_beam_search";
            }
            model = SherpaOnnxCreateOfflineRecognizer(&c);
            if (!model) throw std::runtime_error("Ошибка загрузки GigaAM.");
        }
        auto stream = SherpaOnnxCreateOfflineStream(model);
        if (!stream) throw std::runtime_error("Ошибка потока GigaAM.");
        SherpaOnnxAcceptWaveformOffline(stream, 16000, static_cast<const float *>(samples.bytes),
                                        int32_t(samples.length / sizeof(float)));
        SherpaOnnxDecodeOfflineStream(model, stream);
        const char *json = SherpaOnnxGetOfflineStreamResultAsJson(stream);
        NSString *result = json ? [NSString stringWithUTF8String:json] : nil;
        if (json) SherpaOnnxDestroyOfflineStreamResultJson(json);
        SherpaOnnxDestroyOfflineStream(stream);
        if (!result) throw std::runtime_error("Не удалось прочитать результат GigaAM.");
        return result;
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
    bool _dictation;
    NSString *_hotwords;
    std::unique_ptr<audio2txt::DictationVAD> _detector;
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
    dispatch_async(asr ? _speechQueue : _modelQueue, ^{
        @autoreleasepool {
            id value = nil;
            NSString *error = nil;
            try {
                if (asr) {
                    NSData *pcm = [[NSData alloc] initWithBase64EncodedString:body[@"samples"] options:0];
                    if (!pcm.length || pcm.length % 4 || pcm.length > 22 * 16000 * sizeof(float))
                        throw std::runtime_error("Повреждён блок речи.");
                    // Только диктовка использует Silero. Для обычных записей
                    // не открываем модель и сохраняем общий путь распознавания.
                    if (self->_dictation && !self->_detector) {
                        NSURL *model = [NSBundle.mainBundle URLForResource:@"silero_vad"
                            withExtension:@"onnx" subdirectory:@"PortableEngine"];
                        if (!model) throw std::runtime_error("В сборке отсутствует модель Silero для диктовки.");
                        self->_detector = std::make_unique<audio2txt::DictationVAD>(model.fileSystemRepresentation);
                    }
                    if (self->_dictation && !self->_detector->containsSpeech(
                            static_cast<const float *>(pcm.bytes), pcm.length / sizeof(float))) {
                        // Пустой ответ пропускает только текущий блок. Рабочий
                        // поток продолжит со следующего исходного таймкода.
                        value = @"{\"text\":\"\",\"tokens\":[],\"timestamps\":[]}";
                    } else {
                        value = self->_speech.run(self->_root, pcm, self->_hotwords);
                    }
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

// Возможность выбора для прототипов, собранных с разными графами.
bool Audio2TXTUsesSharedEncoder(void) {
#ifdef A2_WEIGHT_ONLY
    return true;
#else
    return false;
#endif
}

void Audio2TXTInstallInference(WKUserContentController *controller, NSURL *models, NSURL *page) {
    Audio2TXTInstallInferenceForJob(controller, models, page, false, @"");
}

void Audio2TXTInstallInferenceForJob(WKUserContentController *controller, NSURL *models,
                                    NSURL *page, bool dictation, NSString *hotwords) {
    A2Inference *engine = [A2Inference new];
    engine->_root = models;
    engine->_page = page;
    engine->_dictation = dictation;
    engine->_hotwords = dictation ? hotwords : @"";
    auto attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0);
    engine->_speechQueue = dispatch_queue_create("ru.audio2txt.gigaam", attr);
    engine->_modelQueue = dispatch_queue_create("ru.audio2txt.speakers", attr);
    [controller addScriptMessageHandlerWithReply:engine contentWorld:WKContentWorld.pageWorld name:@"inference"];
}
