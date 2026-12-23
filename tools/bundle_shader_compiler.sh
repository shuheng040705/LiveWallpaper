#!/bin/bash
# Standalone WE translator. Downloads are build-time only, pinned and verified.
set -euo pipefail
root=$PWD
dest="$root/$1/Contents/Resources/ShaderCompiler"
work="$root/.build/shader-tools"
mkdir -p "$work" "$dest/bin" "$dest/lib/python3.12/lib-dynload" "$dest/licenses"
cd "$work"
fetch() {
  if [ ! -f "$1.tar.gz" ]; then
    curl -fsSL --retry 2 --max-time 240 "$2" -o "$1.tar.gz.part"
    mv "$1.tar.gz.part" "$1.tar.gz"
  fi
  printf '%s  %s\n' "$3" "$1.tar.gz" | shasum -a 256 -c -
  if [ ! -f "$4/.archive-$3" ]; then
    tar xzf "$1.tar.gz"
    touch "$4/.archive-$3"
  fi
}

case "$(uname -m)" in
  arm64) arch=aarch64; sha=84cb7acbf75264982c8bdd818bfa1ff0f1eb76007b48a5f3e01d28633b46afdf ;;
  x86_64) arch=x86_64; sha=f76a921e71e9c8954cccd00f176b7083041527b3b4223670d05bbb2f51209d3f ;;
  *) echo 'Unsupported architecture' >&2; exit 1 ;;
esac
fetch "$arch" "https://github.com/astral-sh/python-build-standalone/releases/download/20251014/cpython-3.12.12%2B20251014-$arch-apple-darwin-install_only_stripped.tar.gz" "$sha" python
fetch glslang https://codeload.github.com/KhronosGroup/glslang/tar.gz/refs/tags/15.1.0 \
  4bdcd8cdb330313f0d4deed7be527b0ac1c115ff272e492853a6e98add61b4bc glslang-15.1.0
fetch cross https://codeload.github.com/KhronosGroup/SPIRV-Cross/tar.gz/refs/tags/vulkan-sdk-1.4.304.0 \
  635b9b9ed2318df5ac65a0e1db1f92deb1e9c29e9dac30cd4b14eb3d72be5cf3 SPIRV-Cross-vulkan-sdk-1.4.304.0

if [ ! -x venv/bin/cmake ]; then
  python/bin/python3.12 -m venv venv
  printf '%s\n' 'cmake==3.31.6 --hash=sha256:da9d4fd9abd571fd016ddb27da0428b10277010b23bb21e3678f8b9e96e1686e' > cmake.txt
  venv/bin/python -m pip install --disable-pip-version-check --only-binary=:all: --require-hashes -r cmake.txt
fi
flags=(-DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_DEPLOYMENT_TARGET=13.0)
venv/bin/cmake -S glslang-15.1.0 -B glbuild "${flags[@]}" -DBUILD_SHARED_LIBS=OFF \
  -DENABLE_OPT=OFF -DENABLE_HLSL=OFF -DENABLE_GLSLANG_BINARIES=ON -DGLSLANG_TESTS=OFF
venv/bin/cmake --build glbuild --target glslang-standalone -j 6
# The tarball has no .git. Do not embed the app's git tag or the wall clock
# in SPIRV-Cross, as both would invalidate the shader cache on identical builds.
export SOURCE_DATE_EPOCH=$(stat -f %m SPIRV-Cross-vulkan-sdk-1.4.304.0/CMakeLists.txt)
export TZ=UTC
venv/bin/cmake -S SPIRV-Cross-vulkan-sdk-1.4.304.0 -B crossbuild "${flags[@]}" \
  -DCMAKE_DISABLE_FIND_PACKAGE_Git=TRUE \
  -DSPIRV_CROSS_STATIC=ON -DSPIRV_CROSS_SHARED=OFF -DSPIRV_CROSS_ENABLE_TESTS=OFF
venv/bin/cmake --build crossbuild --target spirv-cross -j 6

install -m 755 glbuild/StandAlone/glslang "$dest/bin/glslangValidator"
install -m 755 crossbuild/spirv-cross python/bin/python3.12 "$dest/bin/"
cp python/lib/libpython3.12.dylib "$dest/lib/"
# Built-in extension modules are linked into libpython. No pip, user site or external imports.
rsync -a --exclude '__pycache__' python/lib/python3.12/{*.py,collections,encodings,importlib,json,re} "$dest/lib/python3.12/"
cp python/lib/python3.12/LICENSE.txt "$dest/licenses/CPython.txt"
cp glslang-15.1.0/LICENSE.txt "$dest/licenses/glslang.txt"
cp SPIRV-Cross-*/LICENSE "$dest/licenses/SPIRV-Cross.txt"
cp -R SPIRV-Cross-*/LICENSES "$dest/licenses/"
cp "$root"/tools/{we_runtime.py,we_build_effects.py,we_transpile.py,shader_worker.sb} "$dest/"
cd "$dest"
# Shared headers and utility materials are trusted bundle inputs. Bake a text-only
# snapshot so the worker never needs filesystem access outside its tool directory.
bin/python3.12 -ISB - <<'PYTHON'
import glob, json, os
tree = {}
for pattern in ("shaders/**/*", "materials/**/*.json"):
    for path in sorted(glob.glob("../assets/" + pattern, recursive=True)):
        if os.path.isfile(path) and path.endswith((".json", ".vert", ".frag", ".glsl", ".h")):
            with open(path, encoding="utf-8-sig", errors="replace") as file:
                tree["shared/" + os.path.relpath(path, "../assets")] = file.read()
if "shared/shaders/common.h" not in tree:
    raise SystemExit("Missing assets/shaders/common.h")
with open("shared.json", "w") as out:
    json.dump(tree, out, sort_keys=True)
PYTHON
shasum -a 256 *.py *.sb shared.json bin/* lib/*.dylib | shasum -a 256 | cut -d' ' -f1 > version
for exe in lib/*.dylib bin/*; do codesign --force --sign - "$exe"; done
bin/python3.12 -ISB -c 'import sys; sys.path.insert(0, "."); import we_runtime'
echo "==> Bundled shader compiler $(du -sh . | cut -f1)"
