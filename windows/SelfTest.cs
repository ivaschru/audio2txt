using System.IO.Compression;
using System.Text.Json;

namespace Audio2TXT;

internal static class SelfTest
{
    private static void CheckAutoSync()
    {
        var schedule = new AutoSyncSchedule();
        var now = DateTimeOffset.UtcNow;
        if (schedule.TryStart(now, false, false) || !schedule.TryStart(now, true, false) ||
            schedule.TryStart(now.AddSeconds(119), true, false) ||
            schedule.TryStart(now.AddMinutes(2), true, true) || !schedule.TryStart(now.AddMinutes(2), true, false) ||
            schedule.TryStart(now.AddSeconds(121), false, false) || !schedule.TryStart(now.AddSeconds(122), true, false))
            throw new InvalidDataException("Проверьте запуск синхронизации при открытии и через две минуты.");
    }

    private static void CheckRecordingDate()
    {
        var stamp = DateTimeOffset.UnixEpoch.AddSeconds(1700000000.125).ToOffset(TimeSpan.FromHours(3));
        var local = new Recording { Created = stamp };
        var legacy = JsonSerializer.Deserialize<CloudEntry>("""{"id":"job","version":4,"created":1700050000}""", Library.Json)!;
        var missing = legacy with { NeedsRecordedAt = true };
        var corrected = legacy with { RecordedAt = 1700000000.125 };
        if (local.MissingDate(legacy) != null || local.MissingDate(missing) != corrected.RecordedAt ||
            local.MissingDate(corrected) != null || new Recording().MissingDate(missing) != null)
            throw new InvalidDataException("Дополнять дату можно только для исходной записи по запросу сервера.");

        local.AudioName = "Cabinet.mp3";
        if (local.MissingDate(missing) != corrected.RecordedAt)
            throw new InvalidDataException("Скачивание аудио изменило дату локальной записи.");
        var copy = new Recording { AccountScope = "one", Created = DateTimeOffset.UnixEpoch.AddSeconds(legacy.Created),
            ServerVersion = legacy.Version, AudioName = "Cabinet.mp3", Local = new(new(), []) };
        if (copy.MissingDate(missing) != null || copy.RecordedAt != null)
            throw new InvalidDataException("Время загрузки попало в дату записи.");
        // Дата изменилась без смены версии текста и должна пережить перезапуск.
        copy.ApplyRecordedAt(corrected);
        var saved = JsonSerializer.Deserialize<Recording>(JsonSerializer.Serialize(copy, Library.Json), Library.Json)!;
        if (saved.Created != stamp || saved.RecordedAt != corrected.RecordedAt || saved.MissingDate(missing) != null ||
            !saved.Subtitle.StartsWith(stamp.ToLocalTime().ToString("dd.MM.yyyy HH:mm")))
            throw new InvalidDataException("Дата копии из кабинета не сохранилась.");

        foreach (var date in new[] { local.RecordedAt, null })
        foreach (var payload in new object[] { new DocumentPayload("Текст", 100, null, date),
            new UploadPayload("Текст.wav", 400, "digest", true, date) })
        {
            var json = JsonSerializer.SerializeToElement(payload, Library.Json);
            if (json.TryGetProperty("recordedAt", out var value) != date.HasValue || date.HasValue && value.GetDouble() != date)
                throw new InvalidDataException("Неверное поле recordedAt в запросе.");
        }
    }

    private static void CheckRecordingSwipe()
    {
        var tap = new RecordingSwipe(56);
        tap.Move(-4, 3);
        if (tap.Horizontal || tap.Vertical || tap.Reveal)
            throw new InvalidDataException("Короткое касание должно выбирать запись.");
        var scroll = new RecordingSwipe(56);
        scroll.Move(-7, 18);
        scroll.Move(-60, 35);
        if (!scroll.Vertical || scroll.Reveal || scroll.Offset != 0)
            throw new InvalidDataException("Прокрутка не должна раскрывать корзину.");
        var gesture = new RecordingSwipe(56);
        gesture.Move(-18, 3);
        if (!gesture.Horizontal || gesture.Offset != -18 || gesture.Reveal)
            throw new InvalidDataException("Слабый сдвиг не должен оставлять корзину раскрытой.");
        gesture.Move(-210, 31);
        if (!gesture.Reveal || gesture.Offset != -56)
            throw new InvalidDataException("Свайп открывает только ширину действия.");
        gesture.Move(-9, 3);
        if (gesture.Reveal) throw new InvalidDataException("Возврат пальца должен отменять свайп.");
        gesture.Move(70, 4);
        if (gesture.Offset != 0 || gesture.Reveal)
            throw new InvalidDataException("Сдвиг вправо не должен показывать корзину.");
    }

    private static void CheckPlaybackSeek()
    {
        var actions = new List<string>();
        var seek = new PlaybackSeek(() => actions.Add("pause"),
            t => actions.Add($"seek {(int)t.TotalMilliseconds}"), () => actions.Add("play"));
        var target = TimeSpan.FromMilliseconds(15837);
        seek.Begin(true);
        seek.Change(TimeSpan.FromSeconds(8));
        seek.Change(target);
        if (!seek.Dragging || !actions.SequenceEqual(["pause"]))
            throw new InvalidDataException("Плеер должен оставаться на паузе во время перемотки.");
        seek.Finish(target, false);
        if (seek.Dragging || !actions.SequenceEqual(["pause", "seek 15837", "play"]))
            throw new InvalidDataException("После перемотки нужен один переход с возобновлением.");

        // До первого запуска и после ручной паузы звук не включается.
        actions.Clear();
        seek.Begin(false);
        seek.Change(TimeSpan.FromSeconds(2));
        seek.Finish(target, false);
        if (!actions.SequenceEqual(["seek 15837"]))
            throw new InvalidDataException("Переход с паузы не должен запускать звук.");

        actions.Clear();
        seek.Begin(true);
        seek.Finish(target, true);
        seek.Change(TimeSpan.FromSeconds(1));
        if (!actions.SequenceEqual(["pause", "play", "seek 1000"]))
            throw new InvalidDataException("Отмена перемотки и переход с клавиатуры не сработали.");

        actions.Clear();
        seek.Pending = target;
        if (seek.TakePending() != target || seek.TakePending() != null)
            throw new InvalidDataException("Позиция до открытия должна примениться ровно один раз.");
        seek.Begin(true);
        seek.Pending = target;
        seek.Reset();
        seek.Finish(target, false);
        if (seek.TakePending() != null || !actions.SequenceEqual(["pause"]))
            throw new InvalidDataException("Перемотка не должна переезжать в другую запись.");
    }

    private static void CheckDictionary()
    {
        var settings = new Settings
        {
            DictationHints = "  ПУЛ:  реквест\r\nпул реквест\rФиппо\0 ",
            DictationSpelling = "пул = пулл\r\nпул  реквест → pull request\npull request = каскад\n" +
                "фипо = Fippo\nзнак = $1\nдва слова = два слова\n= пусто\nпул = "
        };
        var dictionary = new TranscriptionDictionary(settings);
        // Правка после начала работы относится уже к следующей расшифровке.
        settings.DictationHints = "другая";
        if (dictionary.Hotwords != "пул реквест\nфиппо" ||
            new TranscriptionDictionary(settings).Hotwords != "другая")
            throw new InvalidDataException("Проверьте подготовку подсказок GigaAM.");

        var payload = JsonSerializer.SerializeToElement(dictionary.StartPayload(), Library.Json);
        var body = payload.GetProperty("dictionary");
        if (body.GetProperty("hints").GetString() != "  ПУЛ:  реквест\nпул реквест\nФиппо\0 " ||
            body.GetProperty("spelling").GetString() != settings.DictationSpelling.ReplaceLineEndings("\n") ||
            body.GetProperty("builtinsEnabled").GetBoolean())
            throw new InvalidDataException("Проверьте словарь в запросе на запуск облачной расшифровки.");

        // Профиль и база из предыдущей версии не содержат переключателя.
        // Начальную замену переносим в редактируемые строки ровно один раз.
        var old = JsonSerializer.Deserialize<Settings>("""
            {"dictionaries":{"account":{"baseline":{"revision":1,"hints":"","spelling":""}}}}
            """, Library.Json)!;
        old.SwitchDictionary("account");
        var profile = old.ActiveDictionary;
        var defaults = new TranscriptionDictionary(old);
        var sample = new Transcript(new(), [new(0, 100, null, "ФИПО, фипо! фипос подфипо фипо_1")]);
        string Render(TranscriptionDictionary rules) => rules.Apply(sample, speakers: false).Cues.Single().Text;
        var empty = JsonSerializer.SerializeToElement(defaults.StartPayload(), Library.Json).GetProperty("dictionary");
        if (profile.Baseline is not { BuiltinsEnabled: true } || empty.GetProperty("builtinsEnabled").GetBoolean() ||
            empty.GetProperty("spelling").GetString() != "фипо = Fippo" || defaults.EffectiveSpelling != "фипо = Fippo" ||
            Render(defaults) != "Fippo, Fippo! фипос подфипо фипо_1")
            throw new InvalidDataException("Проверьте встроенный словарь и загрузку старых настроек.");

        profile.Spelling = "";
        var disabled = new TranscriptionDictionary(old);
        var sent = JsonSerializer.SerializeToElement(disabled.StartPayload(), Library.Json).GetProperty("dictionary");
        if (sent.GetProperty("builtinsEnabled").GetBoolean() || sent.GetProperty("spelling").GetString() != "" ||
            sent.GetProperty("hints").GetString() != "" || disabled.EffectiveSpelling != "" ||
            Render(disabled) != sample.Cues[0].Text || !Render(defaults).StartsWith("Fippo,"))
            throw new InvalidDataException("Проверьте удаление начальной строки и снимок для облака.");

        profile.BuiltinsEnabled = true;
        profile.Spelling = "Фипо = Своё\nСвоё = каскад";
        var custom = new TranscriptionDictionary(old);
        if (custom.EffectiveSpelling != profile.Spelling ||
            Render(custom) != "Своё, Своё! фипос подфипо фипо_1")
            throw new InvalidDataException("Личное написание должно применяться первым и только один раз.");

        // Обе стороны поменяли одно написание по-разному. При построчном
        // объединении сохраняются обе версии, первой идёт строка кабинета.
        var common = new DictionaryRevision(1, "", "фипо = Первое");
        var remote = common with { Revision = 2, Spelling = "фипо = Кабинет" };
        var local = common with { Spelling = "фипо = Компьютер" };
        profile.Spelling = remote.Merge(common, local).Spelling;
        if (profile.Spelling != "фипо = Кабинет\nфипо = Компьютер" ||
            Render(new TranscriptionDictionary(old)) != "Кабинет, Кабинет! фипос подфипо фипо_1")
            throw new InvalidDataException("Проверьте порядок замен при конфликте двух устройств.");

        // Соседние замены, в том числе через границу фрагмента, не должны
        // смещать остальные реплики или объединять разных говорящих.
        var doc = new Transcript(new() { ["1"] = "А", ["2"] = "Б" }, [
            new(0, 100, "1", "ФИПО, знак."),
            new(100, 350, "1", "Проверь «пул"),
            new(200, 300, "1", "РЕКВЕСТ»."),
            new(350, 400, "1", "пул"),
            new(400, 500, "2", "реквест и фипос."),
            new(500, 600, null, "пул"),
            new(600, 700, null, "реквест"),
            new(700, 800, "1", "два"),
            new(800, 900, "1", "слова")
        ]) { DurationMs = 1000 };
        var actual = dictionary.Apply(doc, speakers: true);
        if (actual.Speakers != doc.Speakers || actual.DurationMs != 1000 || !actual.Cues.SequenceEqual([
            new Cue(0, 100, "1", "Fippo, $1."),
            new Cue(100, 350, "1", "Проверь «pull request»."),
            new Cue(350, 400, "1", "пулл"),
            doc.Cues[4], doc.Cues[5] with { Text = "пулл" }, doc.Cues[6], doc.Cues[7], doc.Cues[8]
        ])) throw new InvalidDataException("Проверьте границы и порядок замен с разделением голосов.");

        var plain = doc with { Cues = doc.Cues.GetRange(5, 2) };
        if (!dictionary.Apply(plain, speakers: false).Cues.SequenceEqual([new Cue(500, 700, null, "pull request")]) ||
            new TranscriptionDictionary(new Settings { DictationBuiltinsEnabled = false }).Apply(plain, speakers: false) != plain)
            throw new InvalidDataException("Проверьте замены без разделения голосов и пустой словарь.");
    }

    private static void CheckReadingParagraphs()
    {
        // Одна фраза проходит через техническую границу 15 секунд и паузу
        // ровно в три секунды. В заголовке остаётся только первая позиция.
        var document = new Transcript(new() { ["1"] = "Иван", ["2"] = "Иван" }, [
            new(0, 15000, "1", " Говорил с "),
            new(15000, 17500, "1", " ним "),
            new(20500, 21000, "1", "вчера."),
            new(21000, 22000, "1", "После точки"),
            new(25001, 26000, "1", "После паузы"),
            new(26000, 27000, "2", "Тёзка"),
            new(27000, 27500, null, "Один"),
            new(27500, 28000, null, "Два"),
            new(28000, 28500, " ", "Три"),
            new(28500, 29000, " ", "Четыре")
        ]);
        var before = document.Cues.ToArray();
        var rows = ReadingParagraph.From(document).ToArray();
        if (ReadingParagraph.PlayingAt(rows, 15000) != rows[0] ||
            ReadingParagraph.PlayingAt(rows, 21000) != rows[1] ||
            ReadingParagraph.PlayingAt(rows, 22000) != null ||
            ReadingParagraph.PlayingAt(rows, 0) != rows[0])
            throw new InvalidOperationException("Нарушены границы подсветки при воспроизведении.");
        if (rows.Length != 8 || rows[0].Speaker != "Иван" || rows[0].Text != "Говорил с ним вчера." ||
            !rows.Select(row => row.Segment.Start).SequenceEqual(before.Take(1).Concat(before.Skip(3)).Select(c => c.Start)) ||
            !document.Cues.SequenceEqual(before))
            throw new InvalidDataException("Границы реплик или исходные таймкоды не сохранились.");

        // Старая машинная расшифровка может содержать имена, которые ни
        // разу не встречаются в репликах. Учитываем только реальные метки.
        var left = new Cue(1680, 2960, "1", "Поставь задачу");
        var middle = new Cue(3560, 3600, null, "в");
        var right = new Cue(4160, 4760, "1", "Fippo.");
        var phrase = new Transcript(document.Speakers, [left, middle, right]);
        if (ReadingParagraph.From(phrase).Single().Segment != new Cue(1680, 4760, "1", "Поставь задачу в Fippo.") ||
            TranscriptExport.Plain(phrase, true, true) != "[00:00:01.680] Иван: Поставь задачу в Fippo.\n" ||
            !ReadingParagraph.Segments(phrase, true).SequenceEqual([left, middle, right]) ||
            !phrase.Cues.SequenceEqual([left, middle, right]))
            throw new InvalidDataException("Проверьте предлог внутри фразы и сохранность исходного документа.");

        var edge = phrase with { Cues = [left, middle with { Text = " В " }, right with { Start = 5960, End = 6560 }] };
        if (ReadingParagraph.From(edge).Single().Text != "Поставь задачу В Fippo.")
            throw new InvalidDataException("Проверьте регистр и паузу ровно в три секунды.");
        foreach (var separate in new List<Cue>[]
        {
            [left with { Text = "Задача." }, middle, right],
            [left, middle with { Text = "да" }, right],
            [left, middle with { Text = "в офис" }, right],
            [left, middle with { Text = "в." }, right],
            [left, middle with { Start = 2959 }, right],
            [left, middle with { End = 4161 }, right],
            [left, middle, right with { Start = 5961, End = 6560 }],
            [left, middle, right with { Speaker = "2" }],
            [left, middle, right, new Cue(5000, 5200, "2", "Ответ.")],
            [left with { Speaker = null }, middle, right with { Speaker = null }]
        })
            if (ReadingParagraph.From(phrase with { Cues = separate }).Count() != separate.Count)
                throw new InvalidDataException("Предлог ошибочно объединил независимые реплики.");

        // Отдельное служебное слово между частями одной фразы в диалоге.
        // Даже при одинаковых именах двух людей метки сверяются по ID.
        var question = new Cue(0, 1000, "2", "Пример?");
        var beforeGap = new Cue(2830560, 2845380, "1", "Слово как");
        var lost = new Cue(2845500, 2845540, null, "бы");
        var afterGap = new Cue(2845940, 2890340, "1", "пропало.");
        var call = new Transcript(document.Speakers, [question, beforeGap, lost, afterGap]);
        if (!ReadingParagraph.Segments(call, false).SequenceEqual([question,
                new Cue(2830560, 2890340, "1", "Слово как бы пропало.")]) ||
            !ReadingParagraph.Segments(call, true).SequenceEqual(call.Cues))
            throw new InvalidDataException("Потеряно продолжение в диалоге или изменён ручной текст.");
        var amount = call with { Cues = [beforeGap with { Text = "Всего 18", End = lost.Start - 480 },
            lost with { Text = "000" }, afterGap with { Text = "рублей.", Start = lost.End + 600 }] };
        if (ReadingParagraph.Segments(amount, false).Single().Text != "Всего 18 000 рублей.")
            throw new InvalidDataException("Разорвано число в середине фразы.");
        var stop = call with { Cues = [beforeGap, lost with { Text = "бы." }, afterGap with { Text = "Далее." }] };
        if (!ReadingParagraph.Segments(stop, false).Select(cue => cue.Text).SequenceEqual(["Слово как бы.", "Далее."]))
            throw new InvalidDataException("Потеряна граница после последнего слова фразы.");
        foreach (var unchanged in new List<Cue>[]
        {
            [beforeGap, lost with { Text = "Угу," }, afterGap],
            [beforeGap, lost with { Text = "Давай тогда." }, afterGap with { Text = "Хорошо." }],
            [beforeGap, lost with { Text = "Да" }, afterGap],
            [beforeGap, lost with { Text = "бы." }, afterGap],
            [question with { End = lost.Start + 1 }, beforeGap, lost, afterGap],
            [beforeGap, lost, afterGap with { Speaker = "2" }]
        })
            if (!ReadingParagraph.Segments(call with { Cues = unchanged }, false).SequenceEqual(unchanged))
                throw new InvalidDataException("Самостоятельная реплика присоединена к соседней.");

        var sentence = new Cue(5000, 16160, "1", "«Договорились.»");
        var lead = new Cue(16600, 16640, null, "Вот");
        var rest = new Cue(16760, 20840, "1", "прямо здесь.");
        var reply = new Cue(21000, 21320, "2", "Угу,");
        foreach (var prefix in new[] { "Вот", "Тогда" })
        {
            var raw = call with { Cues = [sentence, lead with { Text = prefix }, rest, reply] };
            var expected = rest with { Start = lead.Start, Text = prefix + " " + rest.Text };
            if (!ReadingParagraph.Segments(raw, false).SequenceEqual([sentence, expected, reply]) ||
                !ReadingParagraph.Segments(raw, true).SequenceEqual(raw.Cues))
                throw new InvalidDataException("Первое слово должно войти в следующую машинную реплику.");
        }
        foreach (var separate in new List<Cue>[]
        {
            [sentence, lead with { Text = "Угу" }, rest],
            [sentence, lead with { Speaker = "2" }, rest],
            [sentence, lead, rest with { Start = 16841 }],
            [question with { End = lead.Start + 1 }, sentence, lead, rest]
        })
            if (!ReadingParagraph.Segments(call with { Cues = separate }, false).SequenceEqual(separate))
                throw new InvalidDataException("Отдельное слово получило чужую метку.");

        foreach (var ending in new[] { ".", "!", "?", "…", ".»", "?”", "!’", "…\"", ".'", "?)", "!»)] " })
        {
            var split = new Transcript(new(), [new(0, 500, "1", "Слово" + ending), new(500, 1000, "1", "Дальше")]);
            if (ReadingParagraph.From(split).Count() != 2)
                throw new InvalidDataException("Пропущен конец фразы " + ending);
        }
    }

    private static void CheckParagraphExport(string root)
    {
        var doc = new Transcript(new() { ["1"] = "Иван" }, [
            new(500, 16500, "1", "Говорил с"), new(15000, 16000, "1", "ним.")
        ]);
        if (TranscriptExport.Plain(doc, true, true) != "[00:00:00.500] Иван: Говорил с ним.\n" ||
            ReadingParagraph.From(doc, true).Count() != 2)
            throw new InvalidDataException("Реплики не совпали с буфером обмена или ручным делением.");

        foreach (var edited in new[] { false, true })
        {
            foreach (var ext in new[] { "txt", "json", "csv", "srt", "vtt" })
            {
                var path = Path.Combine(root, "phrase." + ext);
                TranscriptExport.Save(path, doc, "Тест", false, true, edited);
                var output = File.ReadAllText(path);
                if (ext == "json")
                {
                    using var json = JsonDocument.Parse(output);
                    var cues = json.RootElement.GetProperty("cues");
                    if (cues.GetArrayLength() != (edited ? 2 : 1) || cues[0].GetProperty("start_ms").GetInt32() != 500 ||
                        cues[0].GetProperty("end_ms").GetInt32() != 16500)
                        throw new InvalidDataException("Неверные границы JSON.");
                }
                else if (output.Contains("00:00:15") != edited || output.Contains("Говорил с ним.") == edited ||
                    ext != "txt" && !output.Contains("00:00:16" + (ext == "srt" ? "," : ".") + "500"))
                    throw new InvalidDataException("Неверные границы реплики " + ext);
            }
        }
        if (doc.Cues.Count != 2) throw new InvalidDataException("Экспорт изменил исходную разметку.");
    }

    private static void CheckTranscriptFile(Library library, Transcript document)
    {
        // У карточки из кабинета до первого копирования может не быть
        // ни аудио, ни своей папки. TXT должен совпасть с обычным экспортом.
        var item = new Recording { Title = "Встреча с партнёром" };
        var text = TranscriptExport.Plain(document, true, true);
        var first = library.SaveText(item, text);
        if (Path.GetFileName(first) != "Встреча с партнёром.txt" || File.ReadAllText(first) != text)
            throw new InvalidDataException("У копии TXT неверное название встречи или содержимое.");

        // На диске остаётся один снимок с текущим именем и настройками.
        // При этом не должны меняться аудио и копия одноимённой встречи.
        var other = library.SaveText(new Recording { Title = item.Title }, text);
        var audio = Path.Combine(library.Folder(item), "audio.wav");
        File.WriteAllBytes(audio, [1, 2, 3]);
        item.Title = "План/май: итоги? ";
        var renamed = library.SaveText(item, TranscriptExport.Plain(document, false, false));
        if (Path.GetFileName(renamed) != "План_май_ итоги_.txt" || File.Exists(first) ||
            !File.ReadAllBytes(renamed).SequenceEqual(File.ReadAllBytes(Path.Combine(library.Root, "export.txt"))) ||
            !File.ReadAllBytes(audio).SequenceEqual(new byte[] { 1, 2, 3 }) || File.ReadAllText(other) != text)
            throw new InvalidDataException("При переименовании нужно обновлять только TXT этой записи.");
#if WINDOWS
        // Проверяем реальный формат WPF, не затрагивая системный буфер.
        var data = MainWindow.TranscriptFileData(renamed);
        var files = data.GetFileDropList();
        if (!data.GetDataPresent(System.Windows.DataFormats.FileDrop, false) || files.Count != 1 ||
            files[0] != renamed || data.ContainsText())
            throw new InvalidDataException("В буфер должен передаваться один TXT-файл с именем встречи.");
#endif
        if (Path.GetFileName(library.SaveText(new Recording { Title = " ... " }, text)) != "Расшифровка.txt" ||
            Path.GetFileName(library.SaveText(new Recording { Title = "NUL" }, text)) != "_NUL.txt")
            throw new InvalidDataException("Не обработано пустое или зарезервированное в Windows имя.");
    }

    public static void Run(string? report)
    {
        var root = Path.Combine(Path.GetTempPath(), $"audio2txt-self-test-{Guid.NewGuid():N}");
        try
        {
            CheckAutoSync();
            CheckRecordingDate();
            CheckReadingParagraphs();
            CheckDictionary();
            CheckRecordingSwipe();
            CheckPlaybackSeek();
            // Временный профиль проходит тот же путь, что и при установке.
            // Проверяем первый запуск, повторный вход, выбор в настройках
            // и обновление с сохранённой пользовательской горячей клавишей.
            Directory.CreateDirectory(root);
            var optOut = Path.Combine(root, "disable-usage.once");
            File.WriteAllText(optOut, "");
            var firstLaunch = new Library(root);
            if (firstLaunch.Preferences.SendUsage || File.Exists(optOut) || new Library(root).Preferences.SendUsage)
                throw new InvalidDataException("После установки не сохранён отказ от статистики.");
            firstLaunch.Preferences.SendUsage = true;
            firstLaunch.Preferences.DictationKey = "F6";
            firstLaunch.SaveSettings();
            if (!new Library(root).Preferences.SendUsage)
                throw new InvalidDataException("Выбор в настройках потерян при перезапуске.");
            File.WriteAllText(optOut, "");
            var library = new Library(root);
            if (library.Preferences.SendUsage || library.Preferences.DictationKey != "F6")
                throw new InvalidDataException("Обновление изменило настройки или потеряло отказ.");
            CheckParagraphExport(root);
            var document = new Transcript(new() { ["s1"] = "Говорящий 1" },
                Enumerable.Range(0, 120).Select(i => new Cue(i * 1200, i * 1200 + 1000, "s1", $"Реплика {i + 1}.")).ToList());
            var item = new Recording { Title = "Проверка", Duration = 144000, Local = document };
            library.Add(item);
            var restored = new Library(root).Items.Single();
            if (restored.Local?.Cues.Count != 120 || restored.Id != item.Id)
                throw new InvalidDataException("Библиотека не прочитала сохранённый результат.");

            foreach (var ext in new[] { "txt", "docx", "json", "csv", "srt", "vtt" })
                TranscriptExport.Save(Path.Combine(root, $"export.{ext}"), document, item.Title, false, false);
            CheckTranscriptFile(library, document);
#if WINDOWS
            TranscriptExport.Save(Path.Combine(root, "export.pdf"), document, item.Title, true, true);
            if (!File.ReadAllBytes(Path.Combine(root, "export.pdf")).AsSpan().StartsWith("%PDF-"u8))
                throw new InvalidDataException("PDF не сформирован.");
#endif
            if (!File.ReadAllText(Path.Combine(root, "export.csv")).StartsWith("Начало;Конец;Говорящий;Текст\r\n") ||
                File.ReadAllText(Path.Combine(root, "export.txt")) != TranscriptExport.Plain(document, false, false) ||
                !File.ReadAllText(Path.Combine(root, "export.vtt")).StartsWith("WEBVTT\n\n1\n00:00:00.000 --> 00:00:01.000\n"))
                throw new InvalidDataException("Форматы текста не совпали с контрактом Mac.");
            var subtitles = File.ReadAllText(Path.Combine(root, "export.srt"));
            if (!subtitles.Contains("00:02:22,800 --> 00:02:23,800") ||
                subtitles.Contains("Говорящий") || !subtitles.Contains("Реплика 120"))
                throw new InvalidDataException("Таймкоды субтитров не совпали с расшифровкой.");
            using (var docx = ZipFile.OpenRead(Path.Combine(root, "export.docx")))
                if (docx.GetEntry("word/document.xml") is null) throw new InvalidDataException("Не сформирован DOCX.");
            using var json = JsonDocument.Parse(File.ReadAllText(Path.Combine(root, "export.json")));
            if (json.RootElement.GetProperty("cues").GetArrayLength() != 120 ||
                json.RootElement.GetProperty("title").GetString() != item.Title ||
                json.RootElement.GetProperty("cues")[0].GetProperty("speaker").ValueKind != JsonValueKind.Null ||
                json.RootElement.GetProperty("cues")[119].GetProperty("start_ms").GetInt32() != 142800)
                throw new InvalidDataException("JSON неверно учитывает настройки экспорта.");
            if (report is not null) File.WriteAllText(report, "Проверены перемотка, границы реплик, библиотека, копирование TXT-файла и экспорт 120 реплик.");
        }
        finally
        {
            if (Directory.Exists(root)) Directory.Delete(root, recursive: true);
        }
    }
}
