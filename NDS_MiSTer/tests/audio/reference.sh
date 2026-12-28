#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
python3 -B tests/audio/prepare.py
v=vendor/GuardianSoul/rtl/sound
"${VERILATOR:-verilator}" --binary --timing --assert -j "${JOBS:-2}" --top-module tb_sound_reference \
  -Wno-fatal -Wno-TIMESCALEMOD --Mdir build/sound/model \
  "$v/../ds/nds_dsp_add.sv" "$v/sound_ram.sv" "$v/sound.sv" tests/audio/tb_sound_reference.sv >build/sound/compile.log 2>&1 || { tail -15 build/sound/compile.log; exit 1; }
error=0
for fmt in pcm8 pcm16 adpcm psg noise;do
  build/sound/model/Vtb_sound_reference +TRACE=build/sound/$fmt.txt || error=1
done
exit $error
