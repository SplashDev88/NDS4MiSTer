#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
out=build/sim-mister
mkdir -p "$out"
echo "Building MiSTer integration test, see $out/build.log"
"${VERILATOR:-verilator}" --binary --timing --assert --x-initial 0 -j "${JOBS:-4}" \
    --top-module tb_core -GDIRTY=1 -DMISTER_TEST --Mdir "$out" \
    -Wno-PROCASSWIRE -Wno-fatal -Wno-PINMISSING -Wno-TIMESCALEMOD -f guardian.f \
    rtl/guardian_*.sv tests/altddio_out.sv tests/sdram_chip_model.sv \
    tests/board_pll.sv sys/hps_io.sv GuardianDS.sv tests/tb_core.sv \
    >"$out/build.log" 2>&1 || {
        tail -n 40 "$out/build.log" >&2
        exit 1
    }
exec "$out/Vtb_core" +geometry "$@"
