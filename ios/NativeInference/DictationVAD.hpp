#pragma once

#include <sherpa-onnx/c-api/c-api.h>
#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <memory>
#include <stdexcept>

namespace audio2txt {

// Один экземпляр на диктовку, только на последовательной очереди GigaAM.
// Как в macOS Resources/dictation.py, Silero решает, есть ли речь хотя бы
// где-то в блоке. Границы слов, текст и таймкоды остаются у общего движка.
class DictationVAD {
    static constexpr int windowSize = 512;
    static constexpr float targetRMS = 0.032f;
    std::unique_ptr<const SherpaOnnxVoiceActivityDetector,
                    decltype(&SherpaOnnxDestroyVoiceActivityDetector)> detector{
        nullptr, &SherpaOnnxDestroyVoiceActivityDetector};

public:
    explicit DictationVAD(const char *modelPath) {
        SherpaOnnxVadModelConfig config{};
        config.sample_rate = 16000;
        config.num_threads = 1;
        config.provider = "cpu";
        config.silero_vad.model = modelPath;
        config.silero_vad.window_size = windowSize;
        config.silero_vad.threshold = 0.4f;
        config.silero_vad.min_speech_duration = 0.08f;
        config.silero_vad.min_silence_duration = 0.2f;
        // Явно повторяем значение по умолчанию Python-обёртки Sherpa.
        config.silero_vad.max_speech_duration = 20.0f;
        detector.reset(SherpaOnnxCreateVoiceActivityDetector(&config, 30.0f));
        if (!detector) throw std::runtime_error("Не удалось загрузить модель Silero для диктовки.");
    }

    bool containsSpeech(const float *samples, std::size_t count) {
        // Независимые блоки переиспользуют веса, но не память о речи.
        // Иначе шум сразу за предыдущей фразой может пройти проверку.
        const auto *vad = detector.get();
        SherpaOnnxVoiceActivityDetectorReset(vad);
        if (!count) return false;

        // Тихий ответ из одного слова может не достичь порога Silero.
        // Поднимаем уровень только в окне детектора, без обрезания пиков.
        // Исходный буфер остаётся доступен GigaAM без изменения амплитуды.
        double energy = 0;
        float peak = 0;
        for (std::size_t i = 0; i < count; ++i) {
            energy += static_cast<double>(samples[i]) * samples[i];
            peak = std::max(peak, std::abs(samples[i]));
        }
        const float rms = std::sqrt(energy / count);
        const float gain = rms > 0 && rms < targetRMS
            ? std::min(targetRMS / rms, 1.0f / peak) : 1.0f;

        for (std::size_t offset = 0; offset < count; offset += windowSize) {
            // Последний неполный кадр дополняем тишиной. Память не зависит
            // от длины записи, а первая законченная фраза завершает проверку.
            std::array<float, windowSize> frame{};
            const auto length = std::min(frame.size(), count - offset);
            for (std::size_t i = 0; i < length; ++i) frame[i] = samples[offset + i] * gain;
            SherpaOnnxVoiceActivityDetectorAcceptWaveform(vad, frame.data(), windowSize);
            if (!SherpaOnnxVoiceActivityDetectorEmpty(vad)) return true;
        }
        // Нажатие «Стоп» может оборвать запись до завершающей паузы.
        SherpaOnnxVoiceActivityDetectorFlush(vad);
        return !SherpaOnnxVoiceActivityDetectorEmpty(vad);
    }
};

} // namespace audio2txt
