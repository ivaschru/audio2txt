import Audio2TXTInference
#if AUDIO2TXT_KEYBOARD_COREML || AUDIO2TXT_KEYBOARD_BENCH
import CoreML
#endif
import AVFoundation
import Foundation
import Observation
import UIKit

/// The audio tap runs outside the main actor. Only an explicit Start creates
/// a buffer. In standby even the converter is absent, so earlier speech cannot
/// leak into the next phrase through its filter history.
final class PhraseBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private let target = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
    private var microphone: MicrophonePCM?
    private var converter: AVAudioConverter?
    private var samples = Data()
    private var failure: Error?

    func begin(_ format: AVAudioFormat) throws {
        try lock.withLock {
            let microphone = try MicrophonePCM(format)
            guard let converter = AVAudioConverter(from: microphone.format, to: target) else {
                throw AppError.message("Не удалось настроить микрофон для диктовки.")
            }
            self.converter = converter
            self.microphone = microphone
            samples = Data()
            failure = nil
        }
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        lock.withLock {
            guard let converter, let microphone, failure == nil else { return }
            let pcm: AVAudioPCMBuffer
            do { pcm = try microphone.mono(buffer) }
            catch { failure = error; return }
            // The converter may request several input buffers per call.
            // Deliver this tap exactly once. A Bluetooth route may also need
            // upsampling, hence the capacity depends on both sample rates.
            let size = ceil(Double(buffer.frameLength) * target.sampleRate / buffer.format.sampleRate)
            guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: UInt32(size) + 32) else { return }
            var sent = false
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, available in
                if sent { available.pointee = .noDataNow; return nil }
                sent = true
                available.pointee = .haveData
                return pcm
            }
            if status == .error {
                failure = error ?? AppError.message("Не удалось обработать звук.")
            } else if let channel = output.floatChannelData?[0] {
                samples.append(UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))
            }
        }
    }

    func finish() throws -> Data {
        try lock.withLock {
            defer { microphone = nil; converter = nil; samples = Data(); failure = nil }
            if let failure { throw failure }
            return samples
        }
    }
}

/// One actor per microphone session. Inference must not block audio callbacks,
/// keyboard cancellation, app UI or the shared-container heartbeat.
actor PhraseDecoder {
    private let recognizer = A2PhraseRecognizer()
    #if AUDIO2TXT_KEYBOARD_COREML || AUDIO2TXT_KEYBOARD_BENCH
    private var accelerated: A2PhraseRecognizer?
    #if AUDIO2TXT_KEYBOARD_BENCH
    private(set) var usedCoreML = false
    #endif

    // Весь набор занимает около 500 МиБ на iPhone 15 Pro. Загружаем
    // его только в процессе приложения для одной сессии клавиатуры.
    // Обычному расширению с WebKit эта память не нужна.
    static var stageURLs: [URL] {
        let engine = Bundle.main.bundleURL.appending(path: "PortableEngine")
        return (0..<5).map { engine.appending(path: "Phrase\($0).mlmodelc") }
    }

    func prepare() async throws {
        let config = MLModelConfiguration()
        config.computeUnits = .cpuAndNeuralEngine
        var stages: [MLModel] = []
        for url in Self.stageURLs {
            try Task.checkCancellation()
            stages.append(try await MLModel.load(contentsOf: url, configuration: config))
        }
        try Task.checkCancellation()
        accelerated = A2PhraseRecognizer(encoderStages: stages)
    }
    #endif

    private func recognize(_ pcm: Data) throws -> String {
        let models = ModelStore().root
        #if AUDIO2TXT_KEYBOARD_BENCH
        usedCoreML = false
        #endif
        #if AUDIO2TXT_KEYBOARD_COREML || AUDIO2TXT_KEYBOARD_BENCH
        // Форма энкодера фиксирована – 256 кадров по 10 мс. Для длинной
        // фразы используем обычный движок с перекрытием соседних блоков.
        // Если подготовка ещё идёт, не задерживаем пользователя ради неё.
        if pcm.count <= 40_000 * MemoryLayout<Float>.size, let accelerated,
           let text = try? accelerated.recognize(pcm, models: models),
           !text.isEmpty {
            #if AUDIO2TXT_KEYBOARD_BENCH
            usedCoreML = true
            #endif
            return text
        }
        try Task.checkCancellation()
        #endif
        return try recognizer.recognize(pcm, models: models)
    }

    func decode(_ pcm: Data, dictionary: TranscriptionDictionary) throws -> String {
        try Task.checkCancellation()
        let text = try recognize(pcm)
        try Task.checkCancellation()
        let cue = Transcript.Cue(start: 0, end: pcm.count / 64, speaker: nil, text: text)
        let document = dictionary.apply(to: Transcript(speakers: [:], cues: [cue]), distinguishSpeakers: false)
        let result = document.cues.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        if result.isEmpty { throw AppError.message("Речь не распознана. Попробуйте ещё раз.") }
        return result
    }
}

@MainActor @Observable
final class VoiceInput {
    private(set) var active = false
    private(set) var keyboard = false
    private(set) var phase: DictationChannel.Phase = .ready
    private(set) var until = Date()
    @ObservationIgnored private var background: UIBackgroundTaskIdentifier = .invalid
    @ObservationIgnored private var engine: AVAudioEngine?
    @ObservationIgnored private var configurationObserver: NSObjectProtocol?
    @ObservationIgnored private var buffer = PhraseBuffer()
    @ObservationIgnored private var channel: DictationChannel?
    @ObservationIgnored private var state = DictationChannel.State(session: UUID())
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var decoder: PhraseDecoder?
    #if AUDIO2TXT_KEYBOARD_COREML
    @ObservationIgnored private var preparation: Task<Void, Never>?
    #endif
    @ObservationIgnored private weak var library: Library?

    // Clean an unclaimed reply after the process was killed. The new
    // session ID also makes any surviving old command unusable.
    init() { DictationChannel.shared?.reset() }

    func start(in library: Library, keyboard: Bool) throws {
        self.library = library
        self.keyboard = keyboard
        state = .init(session: UUID())
        if keyboard {
            guard let shared = DictationChannel.shared else {
                throw AppError.message("Нет доступа к папке клавиатуры.")
            }
            shared.reset()
            try FileManager.default.createDirectory(at: shared.folder, withIntermediateDirectories: true)
            channel = shared
        }
        let audio = AVAudioSession.sharedInstance()
        do {
            try audio.setCategory(.playAndRecord, mode: .default,
                                  options: [.mixWithOthers, .defaultToSpeaker, .allowBluetoothHFP])
            try audio.setActive(true)
            let device = AVAudioEngine()
            engine = device
            let input = device.inputNode
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else {
                throw AppError.message("Микрофон недоступен.")
            }
            let sink = PhraseBuffer()
            buffer = sink
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { data, _ in sink.append(data) }
            try device.start()
            active = true
            // Смена входа может остановить движок без interruptionNotification.
            // В обычной диктовке нет таймера клавиатуры. Проверяем именно
            // прежний движок, чтобы позднее событие не отменило новую фразу.
            configurationObserver = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange, object: device, queue: nil
            ) { [weak self, weak device] _ in
                Task { @MainActor in
                    guard let self, let device, self.engine === device, !device.isRunning else { return }
                    self.fail(AppError.message("Микрофон изменился. Начните диктовку заново."))
                }
            }
            let decoder = PhraseDecoder()
            self.decoder = decoder
            if keyboard {
                #if AUDIO2TXT_KEYBOARD_COREML
                // Прогреваем модель, пока пользователь возвращается в
                // редактор. Ошибка загрузки оставляет штатный CPU-путь.
                preparation = Task { _ = try? await decoder.prepare() }
                #endif
                try prepareReturn()
                timer = Task { [weak self] in
                    while !Task.isCancelled {
                        self?.poll()
                        try? await Task.sleep(for: .milliseconds(125))
                    }
                }
            } else {
                try listen(UUID())
            }
        } catch {
            stop()
            throw error
        }
    }

    private func update(_ phase: DictationChannel.Phase) throws {
        state.phase = phase
        state.updated = Date()
        self.phase = phase
        try channel?.publish(state)
    }

    private func prepareReturn() throws {
        work?.cancel()
        work = nil
        _ = try? buffer.finish()
        channel?.discardReply()
        state.phrase = nil
        until = Date().addingTimeInterval(15)
        try update(.ready)
    }

    private func listen(_ id: UUID) throws {
        guard let engine, engine.isRunning else { throw AppError.message("Откройте диктовку заново.") }
        try buffer.begin(engine.inputNode.outputFormat(forBus: 0))
        state.phrase = id
        try update(.listening)
    }

    /// iOS can terminate a keyboard without calling viewWillDisappear.
    /// Its heartbeat bounds the microphone capture in that case. A separate
    /// short grace period covers the swipe back from the containing app.
    /// No session remains armed after completion, cancellation or loss of focus.
    private func poll() {
        guard let channel, active else { return }
        do {
            if (phase == .ready || phase == .listening), engine?.isRunning != true { stop(); return }
            if phase == .ready, until <= Date() { stop(); return }
            if let command = channel.command, state.accepts(command) {
                switch command.action {
                case .record: if phase == .ready { try listen(command.phrase) }
                case .finish: if phase == .listening { finish() }
                case .cancel: stop(); return
                case .close: stop(); return
                }
            } else if state.phrase != nil {
                stop(); return
            }
            if active, Date().timeIntervalSince(state.updated) >= 1 { try update(phase) }
        } catch { fail(error) }
    }

    func finish() {
        guard phase == .listening, let library, let id = state.phrase, let decoder else { return }
        guard engine?.isRunning == true else {
            fail(AppError.message("Микрофон отключён. Повторите диктовку."))
            return
        }
        do {
            let pcm = try buffer.finish()
            #if AUDIO2TXT_KEYBOARD_COREML
            preparation?.cancel()
            preparation = nil
            #endif
            // Finish the single local job under iOS background execution
            // time. Keeping an audio input open to run inference would
            // leave the mic indicator on and compete with screen recording.
            if keyboard {
                background = UIApplication.shared.beginBackgroundTask(withName: "Audio2TXT phrase") { [weak self] in
                    Task { @MainActor in self?.stop() }
                }
            }
            releaseMicrophone()
            try update(.decoding)
            let dictionary = library.dictionary.value
            work = Task { [weak self] in
                let result: Result<String, Error>
                do {
                    let smart = PhraseEditor.enabled
                    let raw = try await decoder.decode(pcm, dictionary: dictionary)
                    try Task.checkCancellation()
                    result = .success(await PhraseEditor.apply(raw, enabled: smart))
                }
                catch { result = .failure(error) }
                guard let self, !Task.isCancelled, self.state.phrase == id else { return }
                if let channel = self.channel {
                    // Cancellation may already have reached disk between
                    // polling ticks. Only the requesting field can collect.
                    do {
                        guard let cmd = channel.command, cmd.action == .finish, self.state.accepts(cmd) else {
                            self.stop()
                            return
                        }
                        let message: String
                        let outcome: DictationChannel.Phase
                        switch result {
                        case .success(let text): message = text; outcome = .result
                        case .failure(let error): message = error.localizedDescription; outcome = .failed
                        }
                        try channel.deliver(.init(session: self.state.session, phrase: id, message: message))
                        try self.update(outcome)
                    } catch { self.fail(error) }
                } else {
                    self.stop()
                    switch result {
                    // Только диктовка из «+». Сценарий с клавиатурой
                    // завершается в соседней ветке с каналом расширения.
                    case .success(let text):
                        library.dictation = text
                        UsageStatistics.shared.record(.dictationOK)
                    case .failure(let error):
                        library.notice = error.localizedDescription
                        UsageStatistics.shared.record(.dictationError)
                    }
                }
            }
        } catch { fail(error) }
    }

    private func fail(_ error: Error) {
        stop()
        library?.error = error.localizedDescription
    }

    private func releaseMicrophone() {
        guard let engine else { return }
        if let configurationObserver {
            NotificationCenter.default.removeObserver(configurationObserver)
            self.configurationObserver = nil
        }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        self.engine = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    func stop() {
        timer?.cancel()
        timer = nil
        work?.cancel()
        work = nil
        releaseMicrophone()
        _ = try? buffer.finish()
        if background != .invalid {
            UIApplication.shared.endBackgroundTask(background)
            background = .invalid
        }
        channel?.reset()
        channel = nil
        #if AUDIO2TXT_KEYBOARD_COREML
        preparation?.cancel()
        preparation = nil
        #endif
        decoder = nil
        state.phrase = nil
        phase = .ready
        active = false
    }
}

#if AUDIO2TXT_KEYBOARD_BENCH || (DEBUG && targetEnvironment(simulator))
import WebKit

/// Drive the actual bundled panel, local origin, audio decoder, worker and
/// repeated requests with a synthetic WAV. No permission is requested by this test.
@MainActor
private final class PanelSmoke: NSObject, WKScriptMessageHandlerWithReply {
    var loaded = false
    var answer: String?
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        let body = message.body as? [String: String]
        switch body?["type"] {
        case "ready": loaded = true
        case "starting", "decoding", "idle": break
        case "listening": replyHandler(true, nil); return
        case "result": answer = body?["text"]
        default: answer = "Ошибка панели " + (body?["text"] ?? "")
        }
        replyHandler(nil, nil)
    }

    func run(_ files: DictationChannel, wav: URL, expected: String = "проверка") async throws {
        let server = try files.makeServer(app: Bundle.main.bundleURL)
        defer { server.stop() }
        let url = try await server.start()
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.preferences.inactiveSchedulingPolicy = .none
        config.userContentController.addScriptMessageHandler(self, contentWorld: .page, name: "phrase")
        let view = WKWebView(frame: .init(x: 0, y: 0, width: 300, height: 50), configuration: config)
        // An off-screen WKWebView can suspend its worker under memory
        // pressure in Simulator. Match the visible input panel during QA.
        let window = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
        window?.addSubview(view)
        view.isUserInteractionEnabled = false
        defer {
            view.evaluateJavaScript("reset()")
            view.stopLoading()
            view.removeFromSuperview()
        }
        view.load(URLRequest(url: url))
        for _ in 0..<150 where !loaded { try await Task.sleep(for: .milliseconds(100)) }
        guard loaded else { throw AppError.message("Панель не открылась") }
        let bytes = try Data(contentsOf: wav).base64EncodedString()
        #if AUDIO2TXT_KEYBOARD_BENCH && !AUDIO2TXT_KEYBOARD_COREML
        // Два последовательных запуска одного и того же worker на тех же
        // PCM и словаре. Не держим вторую копию весов во время измерения.
        // Длинная запись пересекает границу разбиения по паузам. Считаем
        // готовые блоки GPU, чтобы переход на CPU был виден в отчёте.
        for cpu in [false, true] {
            let report = try await view.callAsyncJavaScript("""
                reset();
                const audio = new OfflineAudioContext(1,1,16000);
                const input = Uint8Array.from(atob(wav), c => c.charCodeAt(0));
                const samples = (await audio.decodeAudioData(input.buffer)).getChannelData(0);
                const begin = performance.now();
                const test = new Worker("/audio/local-assets/phrase.js" + (cpu ? "?cpu" : ""));
                let blocks = 0;
                const lines = [];
                function next(initial = false) {
                    return new Promise((resolve, reject) => {
                        test.onerror = e => reject(Error(e.message));
                        test.onmessage = ({data}) => {
                            if (data.type === "failed") reject(Error(data.reason));
                            if (data.label === "gpu-encoded") blocks++;
                            if (data.label === "gpu-unavailable") lines.push("fallback");
                            if (data.label === "gpu-ready" || data.label === "created") {
                                lines.push(data.label + " init " + Math.round(performance.now()-begin) + " ms");
                                // При потере GPU повторный created относится к текущей
                                // фразе. Ждём её результат, как и при обычной работе.
                                if (initial) resolve();
                            }
                            if (data.type === "result") resolve(data.text);
                        };
                    });
                }
                try {
                    const ready = next(true);
                    await ready;
                    for (const count of [1, 3, 14, 1]) {
                        const stride = samples.length + 5000;
                        const pcm = new Float32Array(stride * count - 5000);
                        for (let i=0; i<count; i++) pcm.set(samples, i*stride);
                        const length = Math.round(pcm.length/16);
                        blocks = 0;
                        const result = next();
                        const start = performance.now();
                        test.postMessage({samples:pcm},[pcm.buffer]);
                        const text = await result;
                        const elapsed = Math.round(performance.now()-start);
                        const hits = (text.toLowerCase().match(/проверка/g) || []).length;
                        lines.push(length+" ms -> "+elapsed+" ms, GPU "+blocks+", words "+hits+"/"+count);
                    }
                    return lines.join("\\n");
                } finally { test.terminate(); }
                """, arguments: ["wav": bytes, "cpu": cpu], in: nil, contentWorld: .page)
            KeyboardBenchmark.log(report as? String ?? "Нет отчёта")
        }
        #else
        #if AUDIO2TXT_KEYBOARD_BENCH
        let count = 4
        #else
        let count = 2
        #endif
        for index in 0..<count {
            #if AUDIO2TXT_KEYBOARD_BENCH
            // Повторяем одну запись в двух условиях. В обоих случаях
            // 1451 мс – время самой фразы. В новом варианте веса начинают
            // читаться за секунду до нажатия на микрофон.
            _ = try await view.callAsyncJavaScript("""
                if (index === 0 || index === 1) {
                    reset();
                    if (index === 1) {
                        preload();
                        await new Promise(resolve => setTimeout(resolve, 1000));
                    }
                }
                prepare(current = {});
                await new Promise(resolve => setTimeout(resolve, 1451));
                """, arguments: ["index": index], in: nil, contentWorld: .page)
            let start = ProcessInfo.processInfo.systemUptime
            #endif
            answer = nil
            #if AUDIO2TXT_KEYBOARD_BENCH
            _ = try await view.callAsyncJavaScript("""
                const job = current = {};
                prepare(job);
                window.stage = "init";
                worker.addEventListener("message", event => { window.stage = event.data.label || event.data.type; });
                await decode(job, new Blob([Uint8Array.from(atob(wav), c => c.charCodeAt(0))], {type:"audio/wav"}));
                """, arguments: ["wav": bytes], in: nil, contentWorld: .page)
            #else
            // В симуляторе подменяем только источник звука этой тестовой страницы.
            // Оба жеста проходят через обработчики панели, словарь и настоящий
            // worker. Тест не запрашивает доступ к системному микрофону.
            _ = try await view.callAsyncJavaScript("""
                const bytes = Uint8Array.from(atob(wav), c => c.charCodeAt(0));
                let stopped = 0;
                const track = {stop() { stopped++; }};
                const stream = {getTracks: () => [track], getAudioTracks: () => [track]};
                Object.defineProperty(navigator, "mediaDevices", {
                    configurable: true, value: {getUserMedia: async () => stream}
                });
                window.MediaRecorder = class {
                    start() { this.state = "recording"; }
                    stop() {
                        this.state = "inactive";
                        this.mimeType = "audio/wav";
                        this.ondataavailable({data: bytes});
                        this.onstop();
                    }
                };
                function touch(type, ms, x = 120) {
                    const e = new Event(type, {cancelable: true});
                    Object.defineProperty(e, "changedTouches", {value:[{identifier: 1, clientX:x}]});
                    Object.defineProperty(e, "timeStamp", {value:ms});
                    button.dispatchEvent(e);
                    if (type === "touchstart" && !e.defaultPrevented) throw Error("Лишний click");
                }
                // Между двумя успешными фразами сохраняем worker, чтобы
                // проверить смену словаря на той же странице.
                if (!hold) {
                    touch("touchstart", 0);
                    await Promise.resolve();
                    touch("touchmove", 500, 42);
                    touch("touchend", 520, 42);
                    if (current || stopped !== 1) throw Error("Не отменили фразу смахиванием");
                    stopped = 0;
                }
                // Сравниваем фон до и во время записи для обоих жестов.
                // Эталон берём с самой кнопки, чтобы не дублировать цвет из CSS.
                const idleBackground = getComputedStyle(button).backgroundColor;
                touch("touchstart", 600);
                await Promise.resolve();
                if (current?.recorder?.state !== "recording") throw Error("Нет записи при касании");
                if (getComputedStyle(button).backgroundColor !== idleBackground)
                    throw Error("При записи изменился цвет кнопки диктовки");
                touch("touchend", hold ? 1600 : 680);
                if (!hold) {
                    if (stopped !== 0) throw Error("Тап остановил диктовку");
                    button.click();
                }
                if (stopped !== 1 || !button.disabled) throw Error("Микрофон не остановлен");
                """, arguments: ["wav": bytes, "hold": index == 1], in: nil, contentWorld: .page)
            #endif
            for _ in 0..<30000 where answer == nil { try await Task.sleep(for: .milliseconds(5)) }
            #if AUDIO2TXT_KEYBOARD_BENCH
            KeyboardBenchmark.log("web \(index) \(KeyboardBenchmark.ms(start)) ms")
            #endif
            guard answer?.contains(expected) == true else {
                let stage = try await view.evaluateJavaScript("window.stage") as? String
                throw AppError.message( "GigaAM в панели – " + (answer ?? stage ?? "нет ответа"))
            }
        }
        #endif
    }
}

#endif
#if DEBUG && targetEnvironment(simulator)
extension VoiceInput {
    // Проверяем видимую кнопку и настоящее удаление в поле UIKit. Когда
    // приходит результат, повторные смены режима не должны накапливать
    // обработчики и стирать несколько символов за одно нажатие.
    static func checkEditKey() async throws {
        let input = UITextView()
        input.text = "Привет!"
        input.selectedRange = NSRange(location: 7, length: 0)
        // Реальные кнопки и поле UIKit без канала, модели и микрофона.
        // Проверяем вставку точно в позицию курсора, включая перевод строки.
        let manual = ManualInputKeys { input.insertText($0) }
        for row in [manual.punctuation, manual.spacing] {
            for case let button as UIButton in row.arrangedSubviews {
                button.sendActions(for: .touchUpInside)
            }
        }
        guard input.text == "Привет!,.?!:– \n" else {
            throw AppError.message("Не удалось ввести знаки, пробел и перевод строки")
        }
        input.text = "Привет!"
        input.selectedRange = NSRange(location: 7, length: 0)
        var cancellations = 0
        var document: UUID? = UUID()
        let key = DictationEditKey(document: { document }, deleteBackward: { input.deleteBackward() },
                                   insertReturn: { input.insertText("\n") }, cancelPhrase: { cancellations += 1 })
        func tap(_ label: String) throws {
            let visible = [key.erase, key.cancel].filter { !$0.isHidden }
            guard visible.count == 1, let button = visible.first, button.isEnabled,
                  button.accessibilityLabel == label, button.currentImage != nil else {
                throw AppError.message("Неверная правая кнопка – ожидалась «" + label + "»")
            }
            button.sendActions(for: .touchUpInside)
        }
        try tap("Удалить символ")
        guard input.text == "Привет", cancellations == 0 else {
            throw AppError.message("Не удалось стереть последний символ")
        }
        key.showCancel(true)
        key.showCancel(true)
        guard key.enter.isHidden, !key.enter.isEnabled else {
            throw AppError.message("Ввод доступен до завершения фразы")
        }
        try tap("Отменить фразу")
        guard input.text == "Привет", cancellations == 1 else {
            throw AppError.message("Отмена затронула содержимое поля")
        }
        key.showCancel(false)
        input.selectedRange = NSRange(location: 3, length: 0)
        try tap("Удалить символ")
        guard input.text == "Првет", cancellations == 1 else {
            throw AppError.message("После отмены удаление перед курсором работает неверно")
        }
        // Проверяем отдельную ↵ после отмены. Нажатие и отпускание
        // должны дать один перевод строки точно в позицию курсора.
        input.selectedRange = NSRange(location: 3, length: 0)
        key.enter.sendActions(for: .touchDown)
        guard !key.enter.isHidden, key.enter.isEnabled, input.text == "Првет" else {
            throw AppError.message("Ввод должен срабатывать только по завершённому нажатию")
        }
        key.enter.sendActions(for: .touchUpInside)
        guard input.text == "Прв\nет", cancellations == 1 else {
            throw AppError.message("Ввод не вставил один перевод строки перед курсором")
        }
        // Проверяем реальные события UIButton, в том числе отмену касания
        // до первого повтора и отсутствие удаления при отпускании после серии.
        let erase = key.erase
        input.text = String(repeating: "а", count: 60)
        input.selectedRange = NSRange(location: 60, length: 0)
        // Проверяем результат синхронно, до отпускания и первого тика.
        // Проверка только итоговой длины пропустила бы задержку при нажатии.
        func pressDelete() throws {
            let before = input.text.count
            erase.sendActions(for: .touchDown)
            guard input.text.count == before - 1 else {
                throw AppError.message("При касании ⌫ должен исчезнуть один символ.")
            }
        }
        try pressDelete()
        erase.sendActions(for: .touchUpInside)
        guard input.text.count == 59 else { throw AppError.message("Короткое нажатие ⌫.") }
        try pressDelete()
        // На холодном старте симулятора главный поток может быть занят
        // созданием окна. Ждём именно серию, а не точное время анимации.
        let deadline = ContinuousClock.now + .seconds(5)
        while input.text.count > 56 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        let length = input.text.count
        guard length <= 56 else { throw AppError.message("Нет автоповтора ⌫, осталось \(length).") }
        erase.sendActions(for: .touchUpInside)
        try await Task.sleep(for: .milliseconds(200))
        guard input.text.count == length else { throw AppError.message("Лишнее удаление при отпускании.") }
        for action in [UIControl.Event.touchDragExit, .touchCancel, .touchUpOutside] {
            try pressDelete()
            let afterPress = input.text.count
            erase.sendActions(for: action)
            try await Task.sleep(for: .milliseconds(500))
            if action == .touchDragExit {
                // Палец вернулся и отпустил клавишу после остановки повтора.
                erase.sendActions(for: .touchUpInside)
            }
            guard input.text.count == afterPress else { throw AppError.message("Удаление после отмены жеста.") }
        }
        try pressDelete()
        let beforeCancel = input.text.count
        key.showCancel(true)
        key.showCancel(false)
        try await Task.sleep(for: .milliseconds(500))
        guard input.text.count == beforeCancel else { throw AppError.message("Повтор после смены режима.") }
        try pressDelete()
        let beforeSwitch = input.text.count
        document = UUID()
        try await Task.sleep(for: .milliseconds(550))
        erase.sendActions(for: .touchUpInside)
        guard input.text.count == beforeSwitch else { throw AppError.message("Повтор после смены поля.") }
        document = nil
        try pressDelete()
        let withoutDocument = input.text.count
        try await Task.sleep(for: .milliseconds(500))
        erase.sendActions(for: .touchUpInside)
        guard input.text.count == withoutDocument else { throw AppError.message("Повтор без идентификатора поля.") }
        try tap("Удалить символ")
        guard input.text.count == withoutDocument - 1 else { throw AppError.message("Активация ⌫ без касания.") }
    }

    /// Exercise the real PCM converter and decoder with a synthetic voice.
    /// No microphone permission, user recordings or cloud access are needed.
    @MainActor
    static func smoke(in library: Library) async {
        let voice = library.voice
        let directory = URL.documentsDirectory
        let report = directory.appending(path: "keyboard-smoke.txt")
        let files = DictationChannel(folder: directory.appending(path: "KeyboardTest"))
        defer { voice.stop(); files.reset() }
        do {
            try await checkEditKey()
            let before = library.items.map(\.id)
            try ModelStore().shareRecognition(with: files)
            try await PanelSmoke().run(files, wav: directory.appending(path: "voice-test.wav"))
            let sample = try AVAudioFile(forReading: directory.appending(path: "voice-test.wav"))
            let pcm = AVAudioPCMBuffer(pcmFormat: sample.processingFormat,
                                       frameCapacity: AVAudioFrameCount(sample.length))!
            try sample.read(into: pcm)
            let buffer = voice.buffer
            buffer.append(pcm)
            let discarded = try buffer.finish()
            precondition(discarded.isEmpty)
            try buffer.begin(pcm.format)
            buffer.append(pcm)
            let bytes = try buffer.finish()
            let decoder = PhraseDecoder()
            // Optional long regression fixture. Exercise both the bundled
            // keyboard and the app's native JSCore path on the same PCM.
            // A case-insensitive comparison would hide the original bug.
            let long = directory.appending(path: "long-dictation.wav")
            if FileManager.default.fileExists(atPath: long.path) {
                let expected = "поддерживает наш навык"
                try await PanelSmoke().run(files, wav: long, expected: expected)
                let audio = try AVAudioFile(forReading: long)
                let segment = AVAudioPCMBuffer(pcmFormat: audio.processingFormat,
                                                frameCapacity: AVAudioFrameCount(audio.length))!
                try audio.read(into: segment)
                let source = Data(bytes: segment.floatChannelData![0],
                                  count: Int(segment.frameLength) * MemoryLayout<Float>.size)
                let text = try await decoder.decode(source, dictionary: .empty)
                guard text.contains(expected) else { throw AppError.message("Склейка диктовки – " + text) }
            }
            let fixed = try await decoder.decode(bytes, dictionary: .init(spelling: "проверка = ТЕСТ"))
            guard fixed.contains("ТЕСТ") else { throw AppError.message("Ошибка словаря – " + fixed) }
            do {
                _ = try await decoder.decode(Data(count: 64000), dictionary: .empty)
                throw AppError.message("Тишина распознана как речь")
            } catch AppError.message(let message) where message.hasPrefix("Речь не распознана") {}

            try FileManager.default.createDirectory(at: files.folder, withIntermediateDirectories: true)
            voice.library = library
            voice.decoder = decoder
            voice.channel = files
            voice.active = true
            voice.keyboard = true
            try voice.prepareReturn()
            let session = voice.state.session
            let id = UUID()
            let request = DictationChannel.Command(session: session, phrase: id, action: .record)
            precondition(voice.state.accepts(request))
            precondition(!voice.state.accepts(request, now: Date().addingTimeInterval(5)))
            precondition(!voice.state.accepts(.init(session: UUID(), phrase: id, action: .record)))
            voice.state.phrase = id
            try voice.update(.listening)
            try buffer.begin(pcm.format)
            buffer.append(pcm)
            // In the app the panel repeats its command once a second and
            // the host polls until the reply is collected. Simulate both
            // ends here. A single finish request expires on a slow decode
            // just like a real keyboard that has disappeared from the field.
            var finish = DictationChannel.Command(session: session, phrase: id, action: .finish)
            try files.send(finish)
            voice.finish()
            while voice.active && voice.phase == .decoding {
                try await Task.sleep(for: .milliseconds(125))
                guard voice.active, voice.phase == .decoding else { break }
                if Date().timeIntervalSince(finish.updated) >= 1 {
                    finish.updated = Date()
                    try files.send(finish)
                }
                voice.poll()
            }
            guard files.state?.phase == .result else {
                throw AppError.message("Нет ответа при передаче фразы из приложения в клавиатуру")
            }
            precondition(files.take(session: session, phrase: UUID()) == nil)
            let result = files.take(session: session, phrase: id)
            precondition(result?.lowercased().contains("проверка") == true)
            precondition(files.take(session: session, phrase: id) == nil)
            try files.send(.init(session: session, phrase: id, action: .cancel))
            voice.poll()
            precondition(!voice.active && files.state == nil)
            precondition(!voice.state.accepts(.init(session: session, phrase: id, action: .finish)))
            try FileManager.default.createDirectory(at: files.folder, withIntermediateDirectories: true)
            voice.channel = files
            voice.active = true
            voice.state.phrase = UUID()
            try voice.update(.listening)
            try buffer.begin(pcm.format)
            buffer.append(pcm)
            voice.stop()
            let cancelled = try buffer.finish()
            precondition(cancelled.isEmpty && voice.phase == .ready)
            voice.stop()
            precondition(files.state == nil && library.items.map(\.id) == before && library.dictation == nil)
            try "PASS".write(to: report, atomically: true, encoding: .utf8)
        } catch {
            try? error.localizedDescription.write(to: report, atomically: true, encoding: .utf8)
        }
    }
}
#endif

#if AUDIO2TXT_KEYBOARD_BENCH


/// Режим запуска только для измерений Dev. Файл для проверки входит
/// в тестовую сборку. В измерениях нет доступа к микрофону, редактору
/// пользователя, синхронизации и списку записей.
enum KeyboardBenchmark {
    static let engine = Bundle.main.bundleURL.appending(path: "PortableEngine")
    static var report = ""
    static func log(_ line: String) {
        report += line + "\n"
        try? report.write(to: URL.cachesDirectory.appending(path: "keyboard-benchmark.txt"),
                          atomically: true, encoding: .utf8)
    }

    static func memory() -> Int {
        var info = task_vm_info()
        var size = mach_msg_type_number_t(MemoryLayout<task_vm_info>.size / 4)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(size)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &size)
            }
        }
        return result == KERN_SUCCESS ? Int(info.phys_footprint / 1048576) : -1
    }

    static func ms(_ start: Double) -> Int { Int((ProcessInfo.processInfo.systemUptime - start) * 1000) }

    @available(iOS 18, *)
    static func stats(_ url: URL) async throws -> String {
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuAndNeuralEngine
        let plan = try await MLComputePlan.load(contentsOf: url, configuration: configuration)
        guard case .program(let program) = plan.modelStructure, let main = program.functions["main"] else { return "no plan" }
        var total = 0, neural = 0
        var cost = 0.0
        for op in main.block.operations {
            guard let usage = plan.deviceUsage(for: op) else { continue }
            total += 1
            if case .neuralEngine = usage.preferred {
                neural += 1
                cost += plan.estimatedCost(of: op)?.weight ?? 0
            }
        }
        return "plan \(neural) of \(total), estimated \(cost)"
    }

    static func native(_ pcm: Data, accelerated: Bool) async throws {
        let mode = accelerated ? "coreml" : "cpu"
        let stageURLs = PhraseDecoder.stageURLs
        let start = ProcessInfo.processInfo.systemUptime
        let initial = memory()
        let decoder = PhraseDecoder()
        if accelerated { try await decoder.prepare() }
        log("\(mode) init \(ms(start)) ms, \(initial) -> \(memory()) MiB")
        let dictionary = TranscriptionDictionary(spelling: "проверка = ТЕСТ")
        for i in 0...3 {
            let t = ProcessInfo.processInfo.systemUptime
            let result = try await decoder.decode(pcm, dictionary: dictionary)
            let elapsed = ms(t)
            guard await decoder.usedCoreML == accelerated, result.contains("ТЕСТ") else {
                throw AppError.message("Не совпал движок или текст тестовой фразы")
            }
            log("\(mode) \(i) \(elapsed) ms, \(memory()) MiB")
        }
        // Удвоенная фраза превышает окно модели. Обе части должны
        // сохраниться в одном результате штатного декодера.
        if accelerated {
            let long = try await decoder.decode(pcm + Data(count: 16_000) + pcm, dictionary: dictionary)
            guard await !decoder.usedCoreML, long.components(separatedBy: "ТЕСТ").count == 3 else {
                throw AppError.message("Ошибка длинной фразы")
            }
            log("long CPU PASS")
        }
        if accelerated, #available(iOS 18, *) {
            for url in stageURLs { log(try await stats(url)) }
        }
    }

    @MainActor static func run() async {
        UIApplication.shared.isIdleTimerDisabled = true
        defer { UIApplication.shared.isIdleTimerDisabled = false }
        log("start, thermal \(ProcessInfo.processInfo.thermalState.rawValue)")
        do {
            guard let files = DictationChannel.shared else { throw AppError.message("Нет общей папки") }
            try ModelStore().shareRecognition(with: files)
            let wav = engine.appending(path: "voice-test.wav")
            #if AUDIO2TXT_KEYBOARD_COREML
            let sample = try AVAudioFile(forReading: wav)
            let pcm = AVAudioPCMBuffer(pcmFormat: sample.processingFormat, frameCapacity: AVAudioFrameCount(sample.length))!
            try sample.read(into: pcm)
            let buffer = PhraseBuffer()
            try buffer.begin(pcm.format)
            buffer.append(pcm)
            let bytes = try buffer.finish()
            log("\(bytes.count / 64) ms PCM")
            do { try await native(bytes, accelerated: true) }
            catch { log("Core ML error \(error.localizedDescription.prefix(140))") }
            do { try await native(bytes, accelerated: false) }
            catch { log("CPU error \(error.localizedDescription.prefix(140))") }
            #endif
            try await PanelSmoke().run(files, wav: wav)
            log("done")
        } catch { log("error \(error.localizedDescription.prefix(140))") }
    }
}
#endif
