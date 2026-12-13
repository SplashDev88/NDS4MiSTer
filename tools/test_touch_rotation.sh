#!/usr/bin/env bash
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
test_tmp=$(mktemp -d "${TMPDIR:-/tmp}/nds-touch-rotation.XXXXXX")
trap 'rm -rf "$test_tmp"' EXIT INT TERM

${CXX:-c++} -std=c++17 -O2 -Wall -Wextra -Werror \
  "$repo/tools/standalone_host/test_touch_rotation_geometry.cpp" -o "$test_tmp/geometry"
"$test_tmp/geometry"

docker run --rm --network none -v "$repo:/src:ro" -w /src/tools/standalone_host \
  "${IMAGE:-nds4mister-armhf:ubuntu-24.04}" bash -c '
set -euo pipefail
for test in test_touch_rotation_geometry test_host_touch_rotation test_host_touch_range \
            test_host_touch_mouse test_host_touchpad test_host_motion_input test_host_alternate_controls \
            test_host_display test_host_display_menu; do
  g++ -std=c++17 -O2 -Wall -Wextra -Werror "$test.cpp" -o "/tmp/$test"
  "/tmp/$test"
done
# Compile and execute the regression on the actual production ARM target too.
for test in test_touch_rotation_geometry test_host_touch_rotation test_host_alternate_controls; do
  arm-linux-gnueabihf-g++ -std=c++17 -O2 -Wall -Wextra -Werror -static \
    -mcpu=cortex-a9 -mfpu=neon -mfloat-abi=hard "$test.cpp" -o "/tmp/$test-arm"
  "/tmp/$test-arm"
done
'
