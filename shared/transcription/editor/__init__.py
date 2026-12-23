"""Точка входа Android. Пакет извлечён из подписанного приложения."""
from pathlib import Path
import sys

# Общие правила используют импорты от корня редактора, как на iOS и десктопе.
sys.path.insert(0, str(Path(__file__).resolve().parent))
from format_phrase import format_phrase
