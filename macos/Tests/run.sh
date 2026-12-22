#!/bin/bash
set -euo pipefail
cd -P "$(dirname "$0")/.."
engine="${1:?Pass the verified portable engine directory}"

# Compile the production menu alongside a small host window. Both CI and
# release packaging use this smoke test after their built-in --self-test.
mkdir -p .build/smoke
xcrun swiftc -parse-as-library Sources/Audio2TXT/{Transcript,TranscriptionDictionary,DictionarySync}.swift \
    Tests/TranscriptionDictionarySmoke.swift -o .build/smoke/TranscriptionDictionarySmoke
.build/smoke/TranscriptionDictionarySmoke
xcrun swiftc -parse-as-library Sources/Audio2TXT/LibrarySync.swift Tests/LibrarySyncSmoke.swift \
    -o .build/smoke/LibrarySyncSmoke
.build/smoke/LibrarySyncSmoke
xcrun swiftc -parse-as-library Sources/Audio2TXT/ApplicationMenu.swift Sources/Audio2TXT/NativeActionMenu.swift \
    Sources/Audio2TXT/{Preferences,RenameField,RecordingList}.swift Tests/MenuSmoke.swift \
    -o .build/smoke/MenuSmoke
.build/smoke/MenuSmoke
xcrun swiftc -parse-as-library Sources/Audio2TXT/AudioImport.swift Tests/ImportSmoke.swift \
    -o .build/smoke/ImportSmoke
.build/smoke/ImportSmoke
node Tests/normalize-smoke.mjs "$engine/decoder"
node Tests/progress-smoke.mjs

python3 -B Tests/DictationStitchSmoke.py
python3 -B Tests/DictationParity.py
python3 -B Tests/ModelDownloadSmoke.py
