"""Проверка рабочего декодера диктовки и смены правил в одном процессе."""
import argparse
import io
import json
from pathlib import Path
import subprocess
import sys
from unittest.mock import patch


def decode(models):
    # Берём именно код и Sherpa приложения. Два старта с разными
    # настройками должны использовать одну модель без повторной загрузки.
    import dictation
    import numpy as np

    requests = [{"start": {"hints": "термин", "spelling": "фипо = Fippo"}},
                {"start": {"spelling": "фипо = Другое"}}]
    stream = io.BytesIO(b"".join(json.dumps(r).encode() + b"\n" for r in requests))
    with patch.object(sys, "stdin", io.TextIOWrapper(stream)), patch.object(dictation, "reply") as reply, \
            patch.object(dictation.sherpa_onnx.OfflineRecognizer, "from_transducer",
                         wraps=dictation.sherpa_onnx.OfflineRecognizer.from_transducer) as create, \
            patch.object(dictation, "Spelling", wraps=dictation.Spelling) as spelling:
        dictation.run(models)
        create.assert_called_once()
        options = create.call_args.kwargs
        assert options.get("decoding_method", "greedy_search") == "greedy_search"
        assert not any("hotword" in key or "bpe" in key for key in options)
        assert [call.args[0] for call in spelling.call_args_list][-2:] == ["фипо = Fippo", "фипо = Другое"]
        assert reply.call_count == 3
    # Прогоняем числовой буфер через ту же сборку с настоящими весами.
    model = dictation.recognizer(models)
    sample = model.create_stream()
    sample.accept_waveform(16000, np.zeros(8000, dtype=np.float32))
    model.decode_stream(sample)
    assert not sample.result.text.strip()
    print("GigaAM: одна загрузка при смене словаря, тишина без ложных слов")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("models", type=Path)
    parser.add_argument("--bundle", type=Path, help="Каталог Dictation из сборки приложения")
    parser.add_argument("--child", action="store_true", help=argparse.SUPPRESS)
    args = parser.parse_args()
    if args.child:
        sys.path.insert(0, str(args.bundle or Path(__file__).resolve().parents[2] / "macos/Resources"))
        decode(args.models)
    else:
        # Ограничиваем время только тестового процесса, а не записи пользователя.
        subprocess.run([sys.executable, "-I", "-B", __file__, "--child", *sys.argv[1:]],
                       timeout=30, check=True)
