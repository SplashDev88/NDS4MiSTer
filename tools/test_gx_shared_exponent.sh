#!/usr/bin/env bash
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
test_tmp=$(mktemp -d "${TMPDIR:-/tmp}/nds-shared-exponent.XXXXXX")
trap 'rm -rf "$test_tmp"' EXIT INT TERM

for mode in optimized sanitized; do
  flags=(-O3)
  if [[ $mode == sanitized ]]; then
    flags=(-O1 -g -fno-omit-frame-pointer -fsanitize=address,undefined)
  fi
  ${CXX:-c++} -std=c++17 "${flags[@]}" -Wall -Wextra -Werror \
    -I"$repo/third_party/melonDS/src" "$repo/tools/test_gx_shared_exponent.cpp" \
    -o "$test_tmp/test"
  UBSAN_OPTIONS=halt_on_error=1 "$test_tmp/test"
done

docker run --rm --network none -v "$repo:/src:ro" -w /src \
  "${IMAGE:-nds4mister-armhf:ubuntu-24.04}" bash -c '
set -euo pipefail
arm-linux-gnueabihf-g++ -std=c++17 -O3 -Wall -Wextra -Werror -static \
  -mcpu=cortex-a9 -mfpu=neon -mfloat-abi=hard -Ithird_party/melonDS/src \
  tools/test_gx_shared_exponent.cpp -o /tmp/test-gx-shared-arm
/tmp/test-gx-shared-arm
arm-linux-gnueabihf-g++ -std=c++17 -O3 -Wall -Wextra -Werror -static \
  -mcpu=cortex-a9 -mfpu=neon -mfloat-abi=hard -Ithird_party/melonDS/src \
  tools/benchmark_gx_shared_exponent.cpp -o /tmp/benchmark-gx-shared-arm
arm-linux-gnueabihf-objdump -d /tmp/benchmark-gx-shared-arm >/tmp/shared.dis
for symbol in sharedAttribute; do
  sed -n "/<$symbol>:/,/^$/p" /tmp/shared.dis >/tmp/function.dis
  test -s /tmp/function.dis
  ! grep -Eq "vdiv|vmul|vmla|vcvt|vrecpe|vrecps|__aeabi_[df]|__aeabi_lmul" /tmp/function.dis
  grep -q umull /tmp/function.dis
done
echo "PASS: ARM shared reciprocal attribute loop uses integer multiplies with no floating-point operations"
'
# Compare the complete production clipper against signed division, not a
# second instance of the candidate reciprocal, including attributes and strips.
bash "$repo/tools/test_gx_clip_capacity.sh"
