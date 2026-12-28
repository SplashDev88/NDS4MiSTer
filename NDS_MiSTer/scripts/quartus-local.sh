#!/bin/sh
# Use the existing local NDS4MISTER toolchain. Only the port tree is writable.
set -eu
cd "$(dirname "$0")/.."
shim="$(cd ../NDS4MISTER/.tooling && pwd)/quartus_udev_compat.so"
stage=$1
shift
exec docker run --rm --network none --pull=never --platform linux/amd64 \
    -v "$PWD:/port" -v nds4mister_quartus17_native:/quartus-runtime:ro \
    -v "$shim:/usr/lib/x86_64-linux-gnu/libudev.so.1:ro" \
    -e LD_PRELOAD=/usr/lib/x86_64-linux-gnu/libudev.so.1 \
    -w /port --entrypoint "/quartus-runtime/quartus/bin/quartus_$stage" \
    nds4mister-quartus-runtime:17.0.2 "$@"
