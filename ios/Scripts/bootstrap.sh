#!/bin/bash
# Исходники клиента находятся в папке проекта. Общий движок и два описания
# графов берём из того же коммита, что и у Mac. Локальные веса пользователя
# и его библиотека сюда не попадают, повторная сборка не требует их наличия.
set -euo pipefail
project=$(cd "$(dirname "$0")/.." && pwd)
# Из соседней папки Mac используем только кэш загрузок. Исходники движка
# берём из закреплённого коммита, чтобы новый выпуск Mac не сломал сборку iOS.
repo=$(cd "${1:-"$project/.."}" && pwd)
mac="$repo/macos"
deps="$project/.deps"
bridge="$project/NativeInference"
mkdir -p "$deps"
work=$(mktemp -d "$deps/.ios-engine.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
engine="$work/PortableEngine"
native="$work/Native"
source="$repo"
if [[ $# -eq 0 ]]; then
    revision=d108eb30b4c53b55e1241037942fb04d7e16ec3d
    source="$work/source"
    mkdir -p "$source"
    git -C "$repo" archive "$revision" shared/transcription/portable-engine \
        macos/NativeInference/graphs macos/Resources/silero-LICENSE |
        tar -xf - -C "$source"
fi
mkdir -p "$native/include"
cp "$bridge/"{Inference.h,module.modulemap} "$native/include/"

# Кэш Mac – только источник архивов. Не используем ранее распакованные
# библиотеки: там может быть лишь срез для устройства или только заголовки.
# Фиксируем контрольные суммы и для загрузки, и для локального кэша.
take_file() {
    local cached="$1" url="$2" file="$3" sha="$4"
    if [[ -f "$cached" ]]; then
        cp "$cached" "$file"
    else
        curl --fail --location --silent --show-error --retry 2 "$url" -o "$file"
    fi
    printf '%s  %s\n' "$sha" "$file" | shasum -a 256 -c -
}
ditto "$source/shared/transcription/portable-engine" "$engine"
cd "$work"
while read -r sha name; do
    take_file "$mac/dist/portable-engine/$name" "https://audio2txt.ru/audio/local-assets/portable-v1/$name" "$engine/$name" "$sha"
done < "$engine/wasm.sha256"
(cd "$engine" && shasum -a 256 -c "$project/Scripts/engine.sha256")
# У программы свой интерфейс к WKWebView. Если сюда попадёт копия от Mac
# или старая .deps, сообщение диктовки не дойдёт до нативного обработчика.
cp "$project/EngineHost/"{host.js,prepare.js,index.html} "$engine/"
# Для обеих платформ берём одну формулу из текущего checkout. Скрипт
# интерфейса не меняет закреплённые версии графов или декодеров.
cp "$mac/Resources/EngineHost/progress.mjs" "$engine/"
for wasm in "$engine"/*/*.wasm; do
    gzip -9 -n -c "$wasm" > "$wasm.gz"
    gzip -dc "$wasm.gz" | cmp - "$wasm"
    rm "$wasm"
done
cp "$source/macos/NativeInference/graphs/"{gigaam-weight-only,nemotron-apple}.onnx "$engine/"
cp "$source/macos/Resources/silero-LICENSE" "$engine/"
cp "$repo/shared/transcription/dictation/"{bpe.vocab,GigaAM.LICENSE,dictation.js,dictation-worker.js,silero.js} "$engine/"
# The keyboard uses the same Silero front end as Android. Its ORT binary
# and module loader are already pinned under diarizer/ in the engine.
take_file "$mac/.build/ort.wasm.min.mjs" \
    https://cdn.jsdelivr.net/npm/onnxruntime-web@1.30.0/dist/ort.wasm.min.mjs \
    "$engine/ort.wasm.min.mjs" 219e6a1fc8a9938268d18efca3c91d310bd2f4a59bbd13744df5b2b7fc6cee3b
# Оставляем сведения об авторах, лицензиях и изменениях графов в самом
# приложении. Общий документ ссылается на лицензию в дереве исходников Mac.
sed -e 's/на Mac используется/на iPhone используется/g' \
    -e 's|../../macos/Resources/silero-LICENSE|silero-LICENSE|g' \
    "$repo/shared/transcription/MODELS.md" > "$engine/MODELS.md"
take_file "$mac/.build/silero_vad.onnx" \
    https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/silero_vad.onnx \
    "$engine/silero_vad.onnx" 9e2449e1087496d8d4caba907f23e0bd3f78d91fa552479bb9c23ac09cbb1fd6
(cd "$engine" && shasum -a 256 -c - <<'HASHES'
27f7d3d392ff5d6ec56e1489313fd39ce5b8cdfdd36c6deb0670270bcf0243e6  gigaam-weight-only.onnx
d070d3575fc14f018be4351dca5ecfe3e0d2ca5defbfccbc162d707b20e5b37b  nemotron-apple.onnx
2e63e9a38b6e8fc0c7bc37ce174caca1862870856c6daf5697cfb785e925520b  silero-LICENSE
HASHES
)
cache="$mac/.build/audio2txt-native-deps"
sherpa_version="$(cat "$repo/shared/transcription/sherpa.version")"
take_file "$cache/ios-${sherpa_version}.tar.bz2" \
    "https://github.com/k2-fsa/sherpa-onnx/releases/download/v${sherpa_version}/sherpa-onnx-v${sherpa_version}-ios-no-tts.tar.bz2" \
    ios.tar.bz2 2257e70be8d78a579c05433b0c4d2b3269057145c3f5127622fc9c50da1dbe06
take_file "$cache/ort.zip" \
    https://github.com/csukuangfj/onnxruntime-libs/releases/download/v1.24.4/onnxruntime-ios-static-xcframework-1.24.4.zip \
    ort.zip e26253544e5977ee82821dc201a71ee802f9eec78483005bf5e81352146527c6
tar -xjf ios.tar.bz2 ./build-ios-no-tts/sherpa-onnx.xcframework
unzip -oq ort.zip -d ort
sherpa="$work/build-ios-no-tts/sherpa-onnx.xcframework"
# В комплекте Sherpa старый ONNX Runtime. Для opset 21 Nemotron линкуем
# только 1.24.4, вместе с ним собираются операторы Accelerate сборки 27.
ort="$work/ort/onnxruntime-ios-static-xcframework-1.24.4/onnxruntime.xcframework"
# Программный код редактора зашит в пакет. У расширения тот же Python,
# одна копия весов и свой процесс. Срез для симулятора оставляем отдельным.
take_file "${AUDIO2TXT_PYTHON_IOS:-$cache/python-ios.tar.gz}" \
    https://github.com/beeware/Python-Apple-support/releases/download/3.13-b20/Python-3.13-iOS-support.b20.tar.gz \
    python.tar.gz 817b564fc4cc89be39ae1b165c8e1840efcbbfa3dfdd4e66dc2937319ce229a5
tar -xzf python.tar.gz Python.xcframework
python3 -B "$project/../shared/transcription/prepare_editor.py" "$work/Editor" --ort
cp "$bridge/EditorBridge.h" "$native/include/"
printf '\nmodule Audio2TXTEditor { header "EditorBridge.h" export * }\n' >> "$native/include/module.modulemap"
build_slice() {
    local platform="$1" target="$2" slice="$3" dst="$native/$1"
    mkdir -p "$dst"
    xcrun --sdk "$platform" clang++ -DA2_WEIGHT_ONLY=1 -DA2_APPLE_LINEAR=1 -DA2_APPLE_NEMOTRON=1 \
        -target "$target" -std=c++17 -O3 -fobjc-arc -I"$sherpa/Headers" \
        -I"$ort/ios-arm64/onnxruntime.framework/Headers" -c "$bridge/Inference.mm" -o bridge.o
    # В session.cc.o есть и другие нужные функции. Скрываем в копии
    # архива только заменённую фабрику сессий, чтобы линкер взял нашу.
    xcrun nm -arch arm64 -gU bridge.o | awk '$NF ~ /^__ZN11sherpa_onnx21GetSessionOptionsImplE/ {print $NF}' > factory.txt
    xcrun nmedit -arch arm64 -R factory.txt -o sherpa.a "$sherpa/$slice/libsherpa-onnx.a"
    xcrun libtool -static -arch_only arm64 -o "$dst/libAudio2TXT.a" bridge.o sherpa.a "$ort/$slice/onnxruntime.framework/onnxruntime"
    rm bridge.o sherpa.a
    xcrun --sdk "$platform" clang++ -target "$target" -std=c++17 -O3 -fobjc-arc \
        -I"$work/Python.xcframework/$slice/include/python3.13" \
        -I"$ort/ios-arm64/onnxruntime.framework/Headers" -c "$bridge/EditorBridge.mm" -o "$dst/editor.o"
    ln -s "../../Python.xcframework/$slice/Python.framework" "$dst/Python.framework"
    # Основное приложение уже линкует ORT для GigaAM. Клавиатуре нужен только ORT.
    xcrun lipo "$ort/$slice/onnxruntime.framework/onnxruntime" -thin arm64 -output "$dst/libEditorORT.a" 2>/dev/null ||
        cp "$ort/$slice/onnxruntime.framework/onnxruntime" "$dst/libEditorORT.a"
}
build_slice iphoneos arm64-apple-ios17.0 ios-arm64
build_slice iphonesimulator arm64-apple-ios17.0-simulator ios-arm64_x86_64-simulator
# Меняем только генерируемые ресурсы уже после сборки и проверки обоих
# срезов. Весам и скачанным файлам на iPhone эта операция не нужна.
for folder in PortableEngine Native Editor Python.xcframework; do
    if [[ -d "$deps/$folder" ]]; then mv "$deps/$folder" "$work/$folder.previous"; fi
    mv "$work/$folder" "$deps/"
done
