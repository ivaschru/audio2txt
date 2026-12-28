"""Упаковка проверенного набора Audio2TXT. Модели встреч загружает сам клиент."""
import ast
import hashlib
import io
import json
import os
from pathlib import Path
import subprocess
import shutil
import sys
import tarfile

PROJECT = Path(__file__).resolve().parent
LOCK = json.loads((PROJECT / 'engine.lock.json').read_text())
SHARED = 'shared/transcription/portable-engine/'
MAC = 'macos/Resources/'
ASSETS = 'https://audio2txt.ru/audio/local-assets/portable-v1/'
SILERO = 'https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/silero_vad.onnx'


def fetch(url):
    return subprocess.check_output(['curl', '--fail', '--location', '--silent', '--show-error',
                                    '--proto', '=https', '--retry', '2', url])


def verified(name, data, expected):
    if hashlib.sha256(data).hexdigest() != expected:
        raise ValueError(f'Файл {name} не совпадает с {LOCK["tag"]}')
    return data


def source_files():
    # Для локальной сборки и CI действует один lock. Архив читаем по точным
    # именам, не разворачивая репозиторий или произвольные пути в дистрибутив.
    local = os.environ.get('AUDIO2TXT_MAC_SOURCE')
    # В монорепозитории исходники этой ревизии обычно уже на диске.
    # Для автономной сборки до публикации Git-коммита проверяем их по
    # тому же lock. Старые неполные checkout получают закреплённый архив.
    if not local and all((PROJECT.parent / name).is_file() and
                         hashlib.sha256((PROJECT.parent / name).read_bytes()).hexdigest() == digest
                         for name, digest in LOCK['sources'].items()):
        local = PROJECT.parent
    if local:
        return {name: verified(name, (Path(local) / name).read_bytes(), digest)
                for name, digest in LOCK['sources'].items()}
    revision = LOCK['revision']
    with tarfile.open(fileobj=io.BytesIO(fetch(
            f'https://codeload.github.com/ivaschru/audio2txt/tar.gz/{revision}')), mode='r:gz') as archive:
        return {name: verified(name, archive.extractfile(f'audio2txt-{revision}/{name}').read(), digest)
                for name, digest in LOCK['sources'].items()}


def model_manifest(source):
    # Extract literals from the matching revision without executing upstream
    # installation code. Windows verifies these same digests during setup.
    values = {node.targets[0].id: ast.literal_eval(node.value) for node in ast.parse(source).body
              if isinstance(node, ast.Assign) and isinstance(node.value, (ast.Constant, ast.Dict))}
    # Оставляем исходники движка на закреплённой ревизии. Размер подбираем
    # по её контрольной сумме, а не по имени файла из соседней версии.
    sizes = json.loads((PROJECT.parent / MAC / 'model-sizes.json').read_text())
    rows = []
    def add(group, base, mirror, files):
        for source_name, digest in files.items():
            name = Path(source_name).name
            relative = name if group == 'f19f6cc' else f'{group}/{name}'
            rows.append(dict(file=relative, asset=f'model/{group}/{name}', digest=digest, size=sizes[digest],
                             primary=base + '/' + source_name, mirror=mirror + '/' + name))

    add('f19f6cc', values['ASR'], values['MODEL_MIRROR'], values['MODEL_FILES'])
    mirror = 'https://audio2txt.ru/audio/local-assets/model/'
    group = values['PORTABLE_DIAR_MODEL']
    add(group, values['PORTABLE_DIAR'], mirror + group, values['PORTABLE_DIAR_FILES'])
    group = values['PORTABLE_OVERLAP_MODEL']
    url, name = values['PORTABLE_OVERLAP_URL'].rsplit('/', 1)
    add(group, url, mirror + group, {name: values['PORTABLE_OVERLAP_SHA']})
    return rows


def editor_manifest():
    # Граф диктовки и его имя должны совпадать с текущим Python-воркером.
    # В список ресурсов WebView2 попадают только модели обычных записей.
    source = (PROJECT.parent / MAC / "offline.py").read_text()
    editor = {node.targets[0].id: ast.literal_eval(node.value) for node in ast.parse(source).body
              if isinstance(node, ast.Assign) and isinstance(node.targets[0], ast.Name)
              and node.targets[0].id in {"EDITOR_FILE", "EDITOR_URL", "EDITOR_SHA"}}
    digest = editor["EDITOR_SHA"]
    sizes = json.loads((PROJECT.parent / MAC / "model-sizes.json").read_text())
    return dict(file=editor["EDITOR_FILE"], asset="", digest=digest, size=sizes[digest],
                primary=editor["EDITOR_URL"], mirror="")


def prepare(destination):
    from windows_graphs import build_graphs
    inputs = source_files()
    build_graphs(inputs, destination / 'Graphs')
    destination.mkdir(parents=True, exist_ok=True)
    (destination / 'models.json').write_text(json.dumps(
        model_manifest(inputs[MAC + 'offline.py']), indent=2) + '\n', encoding='utf-8')
    (destination / "editor-model.json").write_text(json.dumps(editor_manifest()), encoding="utf-8")
    engine = destination / 'portable-engine'
    worker = destination / 'Dictation'
    worker.mkdir(parents=True, exist_ok=True)
    for name, data in inputs.items():
        if name.startswith(SHARED) and not name.endswith('wasm.sha256'):
            path = engine / name.removeprefix(SHARED)
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(data)
    for row in inputs[MAC + 'engine.sha256'].decode().splitlines():
        digest, name = row.split()
        path = engine / name
        if name.endswith('.wasm') and not name.startswith('decoder/'):
            # Both neural passes execute in native Sherpa/ORT. Only the
            # original FFmpeg decoder needs a WebAssembly binary on Windows.
            continue
        if name.endswith('.wasm'):
            local = os.environ.get('AUDIO2TXT_WASM')
            data = (Path(local) / name).read_bytes() if local else fetch(ASSETS + name)
            path.write_bytes(verified(name, data, digest))
        else:
            verified(name, path.read_bytes(), digest)

    # Воркеры, разбивка, FFT/декодер, сборка документа и обработка
    # перебиваний остаются исходными. Адаптер только переводит postMessage
    # из интерфейса WKWebView в WebView2 и подключает графы ONNX.
    for name in ['prepare.js', 'host.js', 'progress.mjs', 'index.html']:
        (engine / name).write_bytes(inputs[MAC + 'EngineHost/' + name])
    (engine / 'windows.js').write_bytes((PROJECT / 'WebViewBridge.js').read_bytes())
    page = engine / 'index.html'
    page.write_text(page.read_text().replace('<script type="module"',
        '<script src="/audio/local-assets/windows.js"></script>\n<script type="module"'), encoding='utf-8')
    # The desktop clients ship one dictation protocol from this checkout.
    # The pinned release above still supplies the ordinary recording engine.
    repo = PROJECT.parent
    subprocess.run([sys.executable, "-B", repo / "shared/transcription/prepare_editor.py", worker / "Editor"], check=True)
    # Состав диктовки меняется только при обновлении приложения. Старые
    # окружения Python оставляем на месте, в том числе для отката установки.
    subprocess.run([sys.executable, "-B", repo / "shared/transcription/prepare_sherpa.py",
                    "win_amd64", worker, PROJECT / "obj/sherpa"], check=True)
    for name in ['dictation.py', 'dictation_dictionary.py', 'dictation_stitch.py', 'recognition_rules.py', 'silero-LICENSE']:
        shutil.copyfile(repo / MAC / name, worker / name)
    (worker / 'bpe.vocab').unlink(missing_ok=True)
    shutil.copyfile(repo / 'shared/transcription/dictation/GigaAM.LICENSE', worker / 'GigaAM.LICENSE')
    local = os.environ.get('AUDIO2TXT_VAD')
    detector = Path(local).read_bytes() if local else fetch(SILERO)
    (worker / 'silero_vad.onnx').write_bytes(verified('Silero', detector, LOCK['silero']))
    (destination / 'Audio2TXT-LICENSE.txt').write_bytes(inputs['LICENSE'])
    shutil.copyfile(repo / 'shared/transcription/MODELS.md', destination / 'MODELS.md')
    (destination / 'engine.sha256').write_bytes(inputs[MAC + 'engine.sha256'])
    print(f'{LOCK["tag"]}: проверены общий движок, диктовка и Silero VAD.')


if __name__ == '__main__':
    prepare(Path(sys.argv[1]))
