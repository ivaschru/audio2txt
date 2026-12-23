"""Одна законченная диктовка. Настройки и данные пользователя остаются в клиенте."""
from functools import lru_cache


@lru_cache(maxsize=1)
def editor():
    from voice_editor import Editor
    return Editor()


def format_phrase(text):
    if not text.strip():
        return text
    return editor()(text) or text
