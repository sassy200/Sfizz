#!/bin/bash
# Usage: tests/run.sh   (after ./build.sh or the CI step has fetched and patched sfizz)
set -euo pipefail
cd "$(dirname "$0")/.."
cmake -S . -B build-host -DCMAKE_BUILD_TYPE=Release -DCMAKE_POLICY_VERSION_MINIMUM=3.5 >/dev/null
cmake --build build-host --target sfizz_static -j 4 >/dev/null
rm -rf build-host/test && mkdir -p build-host/test/out
libs=$(find "$PWD/build-host" -name '*.a')
[[ $(uname) == Linux ]] && libs="-Wl,--start-group $libs -Wl,--end-group -lpthread"
[[ $(uname) == Darwin ]] && libs="$libs -framework CoreFoundation"
c++ -std=c++17 -O2 -Isfizz/src tests/engine_test.cpp $libs -lz -o build-host/test/engine_test
cd build-host/test
python3 - <<'PY'
import zipfile
with zipfile.ZipFile('good.zip', 'w', zipfile.ZIP_DEFLATED) as z:
    z.writestr('kit/kit.sfz', '<region> sample=samples/a.txt\n' * 200)
    z.writestr('kit/samples/a.txt', 'x' * 200000)
with zipfile.ZipFile('bad.zip', 'w') as z:
    z.writestr('../escape.txt', 'no')
PY
./engine_test
