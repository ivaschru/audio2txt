"""Упаковать декодер диктовки вместе с приложением, без pip на компьютере пользователя."""
import hashlib
from pathlib import Path
import subprocess
import sys
import tempfile
import zipfile

VERSION = Path(__file__).with_name("sherpa.version").read_text().strip()

# В core для arm64 и universal2 одна версия ORT 1.24.4, но разные
# сборки. На Apple Silicon отдельная сборка заметно быстрее в GigaAM.
# Оставляем универсальный Python-модуль и исходную библиотеку Intel.
ARM_CORE = (
    "f1/23/ed1bf845ff79c9c80ed5f06b637a2381679ce3eae8bae06fefb42067779e",
    "81fb128979500c9fb8ea9edc8b19ede3bdd0d41df0626ecf4a90bca3368e823b",
)

# Пакеты собираются для целевой платформы. Windows-установщик собирает Linux,
# а из универсального macOS-приложения package.sh выделяет оба среза.
# Для каждого wheel закреплены путь на PyPI и SHA-256 всего архива.
WHEELS = {
    "macosx_10_15_universal2": (
        ("00/06/2b57274869b4f0313ebb408dc99165c3a3d4db9689aac67ea45900bd9e64",
         "02fe765f60020a5864eeb75e341d82cbf0362288ee4d2b10eef8422ed5c44a5f"),
        ("42/58/f413c964aed461ea0520a12488fcda84928a333ad5ae741998010eb74da8",
         "cbae5f4a5f34e69652259fcd1423cf3a119c5d82c52c8f4cacb21d88d76be12f"),
    ),
    "win_amd64": (
        ("36/51/3efa9184ef6becd44e0f3dfdd28d0ab451b2075b7b1e849aaecd2e197f79",
         "7eb36418906e32822d340d5e275ad0f476a9647547e54732db1c231ffc9c4bc0"),
        ("8e/f0/aa2bf6c96f2c8d11536710b34d728b9dca0f9101c3b73c20841d17b712dd",
         "1f24ce6a3f50f3bd1b8747c2dc3bc6e9adf7287f3b5dc9b73e68e52408e5abfd"),
    ),
}


def wheel(cache, filename, source):
    prefix, expected = source
    path = cache / filename
    if not path.is_file():
        cache.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=cache) as tmp:
            download = Path(tmp) / filename
            subprocess.run(["curl", "-fsSL", "--retry", "3", "-o", str(download),
                            f"https://files.pythonhosted.org/packages/{prefix}/{filename}"], check=True)
            if hashlib.sha256(download.read_bytes()).hexdigest() != expected:
                raise ValueError(f"Неверная контрольная сумма {filename}")
            download.replace(path)
    elif hashlib.sha256(path.read_bytes()).hexdigest() != expected:
        raise ValueError(f"Неверная контрольная сумма {path}")
    return zipfile.ZipFile(path)


def prepare(target, destination, cache):
    python, core = WHEELS[target]
    # В модуле Python уже есть код Sherpa. Из core нужен только ONNX Runtime
    # для этого модуля и редактора. C/C++ API и примеры в поставку не входят.
    with wheel(cache, f"sherpa_onnx-{VERSION}-cp312-cp312-{target}.whl", python) as package:
        for name in package.namelist():
            if name.startswith("sherpa_onnx/") and name.endswith((".py", ".so", ".pyd")):
                path = Path(package.extract(name, destination))
                if path.suffix == ".so":
                    path.chmod(0o755)
        license_file = f"sherpa_onnx-{VERSION}.dist-info/licenses/LICENSE"
        (destination / "sherpa_onnx/LICENSE").write_bytes(package.read(license_file))

    with wheel(cache, f"sherpa_onnx_core-{VERSION}-py3-none-{target}.whl", core) as package:
        if target == "win_amd64":
            package.extract("sherpa_onnx/lib/onnxruntime.dll", destination)
        else:
            # Модуль запрашивает точное имя через @loader_path, редактор –
            # стабильное короткое имя. Оба открывают одну подписанную библиотеку.
            member = "sherpa_onnx/lib/libonnxruntime.1.24.4.dylib"
            path = Path(package.extract(member, destination))
            # Собираем оба среза на любом Mac до подписи. При упаковке
            # отдельных DMG package.sh оставит нужный срез. Распаковываем
            # второй wheel вне приложения, чтобы не затереть срез Intel.
            filename = f"sherpa_onnx_core-{VERSION}-py3-none-macosx_11_0_arm64.whl"
            with wheel(cache, filename, ARM_CORE) as arm, tempfile.TemporaryDirectory() as tmp:
                native = arm.extract(member, tmp)
                subprocess.run(["lipo", str(path), "-replace", "arm64", native,
                                "-output", str(path)], check=True)
            path.chmod(0o755)
            path.with_name("libonnxruntime.dylib").symlink_to(path.name)


if __name__ == "__main__":
    prepare(sys.argv[1], Path(sys.argv[2]), Path(sys.argv[3]))
