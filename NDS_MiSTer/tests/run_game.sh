#!/bin/sh
# Preload a user-supplied .nds in simulated DDR and observe DS activity.
set -eu
cd "$(dirname "$0")/.."
out=build/sim-game
case " $* " in *" +check_state "*) out=build/sim-states ;; esac
mkdir -p "$out"
python3 scripts/free_boot.py
"${VERILATOR:-verilator}" --binary --timing --assert --x-initial 0 -j "${JOBS:-4}" \
    --top-module tb_core -GDIRTY=0 -DGAME_TEST --Mdir "$out" \
    -Wno-fatal -Wno-PINMISSING -Wno-TIMESCALEMOD -f guardian.f \
    rtl/guardian_core.sv rtl/guardian_storage.sv rtl/guardian_profile.sv rtl/guardian_cart_map.sv rtl/guardian_ddram.sv rtl/guardian_fram.sv rtl/guardian_sdram.sv rtl/guardian_state.sv \
    tests/altddio_out.sv tests/sdram_chip_model.sv tests/tb_core.sv \
    >"$out/build.log" 2>&1 || {
        tail -n 30 "$out/build.log" >&2
        exit 1
    }
exec "$out/Vtb_core" "$@"
