"""Точка входа Android. Пакет извлечён из подписанного приложения."""
from pathlib import Path
import sys

# Общие правила используют импорты от корня редактора, как на iOS и десктопе.
sys.path.insert(0, str(Path(__file__).resolve().parent))
from format_phrase import format_phrase as apply


def format_phrase(raw, model_path):
    # В процессе Android приложение и клавиатура вызывают эту функцию
    # последовательно. Освобождаем большую сессию даже при ошибке редактора.
    import _editor
    try:
        return apply(raw, model_path)
    finally:
        _editor.unload()
