# Audio2TXT для Android

Клиент для Android 8.0 и новее. Записывает звук с микрофона, импортирует аудио и видео и расшифровывает записи на устройстве или в облаке. В карточке с локальной записью можно сохранить аудиофайл и поделиться им. Готовую расшифровку можно выгрузить в TXT, DOCX, PDF, CSV, JSON, SRT и VTT.

## Сборка

Нужны JDK 17, Android SDK 36 и Python 3. Укажите путь к SDK через `ANDROID_HOME` или `sdk.dir` в локальном `local.properties`. Из каталога `android` выполните:

```sh
./gradlew testDebugUnitTest assembleDebug
```

Тестовый APK находится в `app/build/outputs/apk/debug/`. Сборка скачивает компоненты движка и сверяет их с `scripts/engine.sha256`. Для локального зеркала можно задать `AUDIO2TXT_ENGINE_MIRRORS`. Модели для распознавания скачиваются после установки из настроек клиента.

`scripts/check-ui.cjs` проверяет карточку записи, действия с аудио и экспорт текста через Chromium и `playwright-core`.

Код клиента распространяется под [MIT](../LICENSE). [Лицензия Gradle Wrapper](gradle/wrapper/LICENSE-Gradle.txt) · [Лицензии моделей](../shared/transcription/MODELS.md) · [Лицензии сторонних компонентов](app/src/main/assets/notices/).
