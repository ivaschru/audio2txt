"""Копирование CPython и редактора в основное приложение перед подписью Xcode."""
import os
from pathlib import Path
import plistlib
import shutil
import subprocess

app = Path(os.environ["TARGET_BUILD_DIR"]) / os.environ["WRAPPER_NAME"]
bundle = os.environ["PRODUCT_BUNDLE_IDENTIFIER"]
deps = Path(os.environ["SRCROOT"]) / ".deps"
python = deps / "Python.xcframework"
device = os.environ["PLATFORM_NAME"] == "iphoneos"
frameworks = python / ("ios-arm64" if device else "ios-arm64_x86_64-simulator")
def package_extensions():
    # Стандартная схема CPython на iOS. Загрузчик находит указатель .fwork
    # в sys.path и открывает бинарник в подписанном Frameworks. Отдельные
    # сетевые или сторонние модули редактору не нужны.
    extensions = frameworks / "lib-arm64/python3.13/lib-dynload"
    (app / "extensions").mkdir(exist_ok=True)
    template = plistlib.loads((python / "build/iOS-dylib-Info-template.plist").read_bytes())
    for name in ("array", "math", "unicodedata", "_json", "_struct", "_opcode", "_bisect", "_heapq"):
        file = next(extensions.glob(name + ".*.so"))
        target = app / "Frameworks" / (name + ".framework")
        target.mkdir(exist_ok=True)
        info = dict(template, CFBundleExecutable=name, CFBundlePackageType="FMWK",
                    CFBundleIdentifier=bundle + "." + name.replace("_", "py"))
        (target / "Info.plist").write_bytes(plistlib.dumps(info))
        shutil.copyfile(file, target / name)
        (target / name).chmod(0o755)
        marker = app / "extensions" / file.with_suffix(".fwork").name
        marker.write_text(str((target / name).relative_to(app)) + "\n")
        (target / (name + ".origin")).write_text(str(marker.relative_to(app)) + "\n")
        if (extensions / (name + ".xcprivacy")).is_file():
            shutil.copyfile(extensions / (name + ".xcprivacy"), target / "PrivacyInfo.xcprivacy")



# Копируется только исполняемая часть платформы, выбранной схемой Xcode.
# При повторной сборке не оставляем удалённые модули от предыдущей версии.
(app / "Frameworks").mkdir(exist_ok=True)
def replace_tree(source, destination, *exclude):
    if destination.exists():
        shutil.rmtree(destination)
    shutil.copytree(source, destination, ignore=shutil.ignore_patterns(*exclude))

replace_tree(deps / "Editor", app / "Editor", "_editor.py", "__pycache__")
replace_tree(frameworks / "Python.framework", app / "Frameworks/Python.framework",
             "Headers", "Modules", "_CodeSignature")
replace_tree(python / "lib/python3.13", app / "stdlib", "__pycache__", "test",
             "tests", "site-packages", "*.pyc", "idlelib", "tkinter", "turtledemo", "ensurepip")
package_extensions()
identity = os.environ.get("EXPANDED_CODE_SIGN_IDENTITY")
if identity:
    for target in (app / "Frameworks").glob("*.framework"):
        if target.stem == "Python" or (target / (target.stem + ".origin")).exists():
            subprocess.run(["/usr/bin/codesign", "--force", "--sign", identity,
                            "--timestamp=none", target], check=True)
