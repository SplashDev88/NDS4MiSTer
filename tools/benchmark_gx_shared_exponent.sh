#!/usr/bin/env bash
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
out=${1:?Usage: benchmark_gx_shared_exponent.sh OUTPUT_DIRECTORY}
mkdir -p "$out"
out=$(cd "$out" && pwd)
${CXX:-c++} -std=c++17 -O3 -Wall -Wextra -Werror \
  -I"$repo/third_party/melonDS/src" "$repo/tools/benchmark_gx_shared_exponent.cpp" \
  -o "$out/benchmark-native"
"$out/benchmark-native" | tee "$out/benchmark-native.log"
docker run --rm --network none -v "$repo:/src:ro" -v "$out:/out" -w /src \
  "${IMAGE:-nds4mister-armhf:ubuntu-24.04}" bash -c '
set -euo pipefail
arm-linux-gnueabihf-g++ -std=c++17 -O3 -Wall -Wextra -Werror -static \
  -mcpu=cortex-a9 -mfpu=neon -mfloat-abi=hard -Ithird_party/melonDS/src \
  tools/benchmark_gx_shared_exponent.cpp -o /out/benchmark_gx_shared_exponent
arm-linux-gnueabihf-objdump -d /out/benchmark_gx_shared_exponent >/out/benchmark.arm.dis
/out/benchmark_gx_shared_exponent
' | tee "$out/benchmark-arm-emulated.log"
echo "ARM emulation timings are diagnostic; run the ARM binary on the MiSTer for performance evidence."
