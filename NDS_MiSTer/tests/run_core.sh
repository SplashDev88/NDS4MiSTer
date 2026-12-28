#!/bin/sh
# Builds and runs the two-CPU smoke test without any third-party game data.
# MEM_DIRTY=1 exercises the full hardware boot clear. Set VERILATOR to a
# tool path if needed. Pass +geometry for the 3D quad and +traceboot for PCs.
set -eu
cd "$(dirname "$0")/.."
verilator=${VERILATOR:-verilator}
dirty=${MEM_DIRTY:-0}
case $dirty in
    0|1) ;;
    *) echo "MEM_DIRTY must be 0 or 1" >&2; exit 2 ;;
esac
out=build/sim-core-$dirty
mkdir -p "$out"
echo "Building DS smoke test, see $out/build.log"
"$verilator" --binary --timing --assert --x-initial 0 -j "${JOBS:-4}" \
    --top-module tb_core -GDIRTY="$dirty" --Mdir "$out" \
    -Wno-fatal -Wno-PINMISSING -Wno-TIMESCALEMOD -f guardian.f \
    rtl/guardian_core.sv rtl/guardian_storage.sv rtl/guardian_profile.sv rtl/guardian_cart_map.sv rtl/guardian_ddram.sv rtl/guardian_fram.sv rtl/guardian_sdram.sv rtl/guardian_state.sv \
    tests/altddio_out.sv tests/sdram_chip_model.sv tests/tb_core.sv \
    >"$out/build.log" 2>&1 || {
        tail -n 40 "$out/build.log" >&2
        exit 1
    }
exec "$out/Vtb_core" "$@"
