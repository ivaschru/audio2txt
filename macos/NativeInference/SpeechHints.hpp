#pragma once

#import <Foundation/Foundation.h>
#include <sherpa-onnx/c-api/c-api.h>
#include <stdexcept>
#include <string>

namespace audio2txt {
// Both Apple clients construct one recognizer per recording, independently
// of VAD and speaker detection. Sherpa reads the BPE table and hint file
// synchronously. Keep both paths alive through construction and remove the
// job-specific file on the same queue, including on failure or cancellation.
inline const SherpaOnnxOfflineRecognizer *createRecognizer(
    SherpaOnnxOfflineRecognizerConfig &config, NSString *hotwords, NSString *resourceDirectory) {
    if (!hotwords.length) {
        config.decoding_method = "greedy_search";
        return SherpaOnnxCreateOfflineRecognizer(&config);
    }

    NSURL *file = [NSBundle.mainBundle URLForResource:@"bpe" withExtension:@"vocab" subdirectory:resourceDirectory];
    if (!file) throw std::runtime_error("В сборке отсутствует словарь модели GigaAM.");
    struct HintFile {
        NSURL *url;
        ~HintFile() { [NSFileManager.defaultManager removeItemAtURL:url error:nullptr]; }
    } hints{[NSFileManager.defaultManager.temporaryDirectory URLByAppendingPathComponent:NSUUID.UUID.UUIDString]};
    if (![[hotwords stringByAppendingString:@"\n"] writeToURL:hints.url atomically:YES
                                               encoding:NSUTF8StringEncoding error:nullptr])
        throw std::runtime_error("Не удалось подготовить подсказки для распознавания.");

    const std::string vocabulary(file.fileSystemRepresentation), hintPath(hints.url.fileSystemRepresentation);
    config.model_config.modeling_unit = "bpe";
    config.model_config.bpe_vocab = vocabulary.c_str();
    config.hotwords_file = hintPath.c_str();
    config.hotwords_score = 1.5;
    config.decoding_method = "modified_beam_search";
    return SherpaOnnxCreateOfflineRecognizer(&config);
}
}
