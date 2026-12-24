"""Одна законченная диктовка. Настройки и данные пользователя остаются в клиенте."""
from functools import lru_cache


@lru_cache(maxsize=1)
def editor():
    from voice_editor import Editor
    return Editor()


def format_phrase(text, model_path):
    if not text.strip():
        return text
    import _editor
    # Один процесс использует одну закреплённую версию. Если установка ещё
    # не завершена, сохраняем распознанную фразу и не создаём сессию ONNX.
    from pathlib import Path
    if not Path(model_path).is_file():
        return text
    _editor.model_path = str(model_path)
    return editor()(text) or text
