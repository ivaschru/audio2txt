# Audio2TXT для Windows

Клиент WPF для Windows 10 22H2 и Windows 11 x64. Записывает микрофон и звук выбранного системного выхода, расшифровывает записи на устройстве или в облаке и поддерживает диктовку. Записанный WAV можно открыть из карточки в Проводнике. Готовая расшифровка выгружается в TXT, DOCX, PDF, CSV, JSON, SRT и VTT.

## Сборка

Нужны .NET SDK 10, Python 3.12 с `onnx==1.19.1`, Bash, NSIS, curl и unzip. Из каталога `windows` выполните:

```sh
./build.sh
AUDIO2TXT_SELF_CONTAINED=true ./build.sh
```

Установщики появятся в `bin/windows-release`. Компактная версия требует Windows Desktop Runtime 10 x64. Для локальной расшифровки нужен Microsoft Edge WebView2 Runtime. [Файл версий движка](engine.lock.json) закрепляет ревизию общих исходников и контрольные суммы. `AUDIO2TXT_MAC_SOURCE`, `AUDIO2TXT_WASM`, `AUDIO2TXT_VAD` и `AUDIO2TXT_UV_ARCHIVE` позволяют использовать локальные копии с той же сверкой.

Кросс-платформенные проверки библиотеки, сведения дорожек и экспорта запускаются командой `dotnet run --project Tests/Portable.csproj -c Release`. Проверки интерфейса и захвата требуют Windows.

Код клиента распространяется под [MIT](../LICENSE). [Лицензии моделей](../shared/transcription/MODELS.md) · [Сведения о моделях Windows](Resources/Model-NOTICE.txt).
