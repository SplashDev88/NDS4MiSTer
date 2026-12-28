#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Build once and exercise both capacities with blank and preseeded NAND.
set -eu
cd "$(dirname "$0")/.."
python3 -B tests/nand_probe.py
small=build/nand-probes/NDS_NANDProbe_8M.nds
large=build/nand-probes/NDS_NANDProbe_16M.nds
sh tests/run_game.sh "+game=$small" +nand_test +frames=3
sim=build/sim-game/Vtb_core
"$sim" "+game=$small" +nand_test +nand_seeded +frames=3
"$sim" "+game=$large" +nand_test +slow_ddr +frames=3
"$sim" "+game=$large" +nand_test +nand_seeded +frames=3
