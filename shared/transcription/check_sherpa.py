"""Регрессия GigaAM при повторении подсказки. Нужны только четыре файла модели."""
import argparse
from collections import Counter
from pathlib import Path
import subprocess
import sys
import tempfile


def decode(models):
    import numpy as np
    import sherpa_onnx

    # Слишком сильная подсказка заставляет NeMo снова выбирать слово
    # вместо перехода к следующему кадру даже на тишине. Это специальный
    # вход теста, вес в приложениях по-прежнему равен 1.5.
    with tempfile.TemporaryDirectory() as directory:
        hints = Path(directory) / "hints.txt"
        hints.write_text("да\n", encoding="utf-8")
        recognizer = sherpa_onnx.OfflineRecognizer.from_transducer(
            encoder=str(models / "encoder.int8.onnx"), decoder=str(models / "decoder.onnx"),
            joiner=str(models / "joiner.onnx"), tokens=str(models / "tokens.txt"),
            sample_rate=16000, feature_dim=64, num_threads=1, model_type="nemo_transducer",
            decoding_method="modified_beam_search", modeling_unit="bpe",
            bpe_vocab=str(Path(__file__).parent / "dictation/bpe.vocab"),
            hotwords_file=str(hints), hotwords_score=10_000,
        )
        stream = recognizer.create_stream()
        stream.accept_waveform(16000, np.zeros(8000, dtype=np.float32))
        recognizer.decode_stream(stream)
        frames = Counter(stream.result.timestamps)
        # Пустой ответ или обычное распознавание без словаря не проверяют
        # дефект. Должны дойти до предела и продолжить на следующих кадрах.
        assert len(frames) > 1 and max(frames.values()) == 10, frames
        print(f"Sherpa {sherpa_onnx.__version__}: {len(frames)} кадров, до 10 символов на кадр")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("models", type=Path)
    parser.add_argument("--bundle", type=Path, help="Каталог Dictation из сборки приложения")
    parser.add_argument("--child", action="store_true", help=argparse.SUPPRESS)
    args = parser.parse_args()
    if args.child:
        if args.bundle:
            sys.path.insert(0, str(args.bundle))
        decode(args.models)
    else:
        # На 1.12.40 нативная функция не возвращает управление в Python.
        # Ограничиваем время только тестового процесса, а не записи пользователя.
        subprocess.run([sys.executable, "-I", "-B", __file__, "--child", *sys.argv[1:]],
                       timeout=30, check=True)
