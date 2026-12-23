#!/bin/bash
set -euo pipefail
cd -P "$(dirname "$0")"

# Use the release engine and build script locally and in CI. The build already
# runs --self-test. Explicit ad-hoc signing keeps this command independent of
# the developer's production keychain identity.
engine="$(./prepare-portable-engine.sh)"
AUDIO2TXT_PORTABLE_ENGINE="$engine" AUDIO2TXT_SIGN_IDENTITY=- ./build.sh

./Tests/run.sh "$engine"

# Тесты подставляют ответы HTTP внутри URLSession, без сети и реального аккаунта.
swift test

# Match the resident dictation worker's Python and ONNX runtime. The smoke
# needs only the tiny bundled VAD and runs outside release signing.
python_test() {
    uv run --isolated --no-project --python 3.12 \
        --with numpy==2.2.6 \
        python -I -B "$@"
}
python_test Tests/DictationVADSmoke.py
# Весов GigaAM нет в чистом checkout. В проверке с моделями передаётся
# только их каталог. Тишину и словарь тест создаёт самостоятельно.
if [[ -n "${AUDIO2TXT_TEST_MODELS:-}" ]]; then
    python_test ../shared/transcription/check_sherpa.py "$AUDIO2TXT_TEST_MODELS" --bundle "$PWD/dist/Audio2TXT.app/Contents/Resources/Dictation"
fi
