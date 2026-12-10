# Audio2TXT для macOS

Audio2TXT записывает микрофон и звук Mac, расшифровывает аудио на устройстве или через Audio2TXT и помечает говорящих. Запись можно начать из строки меню. В библиотеке доступны плеер, переименование и экспорт текста. Локальная обработка после загрузки моделей работает без подключения к сети.

## Установка

Нужна macOS 15 или новее. Версии для Apple Silicon и Intel публикуются в [GitHub Releases](https://github.com/ivaschru/audio2txt-mac/releases). Универсальная версия 1.0.1 также доступна на [audio2txt.ru](https://audio2txt.ru/audio/assets/macos/Audio2TXT-1.0.1-25-macOS-universal.dmg).

## Сборка

Для сборки на Apple Silicon понадобятся Xcode с инструментами командной строки и [uv](https://docs.astral.sh/uv/). Сценарий подготовки загружает закреплённые версии Node.js и WASM и проверяет SHA-256. Веса моделей скачиваются самим приложением.

```bash
./prepare-portable-engine.sh
AUDIO2TXT_PORTABLE_ENGINE="$PWD/dist/portable-engine" ./build.sh
./make-dmg.sh
```

Приложение появится в `dist/Audio2TXT.app`. Для универсального приложения укажите также `AUDIO2TXT_INTEL_UV` с путём к Intel-версии той же версии uv. Официальные образы подписаны Developer ID и нотариализованы Apple.

## Расшифровка

Правила подготовки аудио, распознавания, определения говорящих и сборки реплик общие для клиентов Audio2TXT. Реализация может быть разной на разных платформах. Для одинаковых входа и настроек сравниваем текст, таймкоды и говорящих на общих контрольных записях.

## Лицензия

Код Audio2TXT распространяется под [MIT](LICENSE). Условия сторонних компонентов сохранены рядом с ними в `Resources` и `PortableEngine`. Соответствующие исходники FFmpeg для опубликованной сборки доступны под LGPL-2.1-or-later. [Исходники FFmpeg](https://audio2txt.ru/audio/local-assets/portable-v1/decoder/ffmpeg-portable-source.tar.gz)
