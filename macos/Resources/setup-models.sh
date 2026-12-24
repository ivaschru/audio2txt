#!/bin/bash
set -euo pipefail
uv_bin="$1"
runner="$2"
root="$3"
mkdir -p "$root"
# Keep the managed interpreter and package cache under the app's local data
# folder, independent of Homebrew and developer tools on a clean Mac.
export UV_PYTHON_INSTALL_DIR="$root/interpreters"
export UV_CACHE_DIR="$root/cache"
export UV_NO_PROGRESS=1
if [[ ! -x "$root/python/bin/python" ]]; then
    "$uv_bin" --no-config venv --managed-python --python 3.12 "$root/python"
fi
exec "$root/python/bin/python" -I "$runner" setup "$root" "$uv_bin" "${4:-speech}"
