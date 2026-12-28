SHELL := /bin/sh
IV := iverilog -g2012
POCKET := vendor/GuardianSoul/rtl/pocket
TESTS := profile save_parity audio loader autosave input startup cycle footer video fram ddram sdram save overlay tate grid framebuffer state resolution display display_fit load_blank mic

.PHONY: test smoke sim-mister diagnostic hardware boot $(TESTS)
test: $(TESTS) bg-stride
	python3 tests/check_menu.py
	python3 -m unittest discover -s tests -p 'test_*.py'

build:
	mkdir -p $@

$(TESTS): %: build/tb_%
	vvp $<

build/tb_tate: rtl/guardian_display.sv rtl/guardian_overlay.sv tests/tb_tate.sv | build
	$(IV) -s tb_tate -o $@ $^

build/tb_footer: sys/osd.v

build/tb_%: rtl/guardian_%.sv tests/tb_%.sv | build
	$(IV) -s tb_$* -o $@ $^

build/tb_autosave: rtl/guardian_save.sv tests/tb_autosave.sv | build
	$(IV) -s tb_autosave -o $@ $^

build/tb_mic: vendor/GuardianSoul/rtl/ds/nds_dsp_add2.sv vendor/GuardianSoul/rtl/ds/nds_spi.sv tests/tb_mic.sv | build
	$(IV) -s tb_mic -o $@ $^
build/tb_cycle: rtl/guardian_input.sv tests/tb_cycle.sv | build
	$(IV) -s tb_cycle -o $@ $^

.PHONY: sim-scaler sim-scaler-hd
sim-scaler: | build
	tests/run_scaler.sh
sim-scaler-hd: | build
	tests/run_scaler.sh --full-hd

build/tb_display_fit: rtl/guardian_display.sv tests/tb_display_fit.sv | build
	$(IV) -s tb_display_fit -o $@ $^

build/tb_resolution: tests/tb_resolution.sv rtl/guardian_resolution.svh | build
	$(IV) -s tb_resolution -o $@ $<
build/tb_framebuffer: rtl/guardian_ddram.sv
build/tb_state: $(POCKET)/nds_cdc.sv $(POCKET)/nds_ss.sv
build/tb_sdram: tests/altddio_out.sv tests/sdram_chip_model.sv \
  $(POCKET)/nds_cdc.sv $(POCKET)/nds_sdram_bus.sv $(POCKET)/nds_sdram_mc.sv $(POCKET)/nds_x2b.sv

boot:
	python3 scripts/boot.py

smoke: boot
	tests/run_core.sh +geometry

.PHONY: sim-startup
sim-startup: boot free-boot
	tests/run_mister.sh +free_boot +direct +startup_menu +gap48

sim-mister: boot free-boot sim-osd
	tests/run_mister.sh +free_boot

diagnostic: boot
	tests/run_core.sh +geometry +emit_nds

hardware: boot
	quartus_sh --flow compile GuardianDS
	cp output_files/GuardianDS.rbf output_files/NDS.rbf

VERILATOR ?= verilator
JOBS ?= 4
.PHONY: sim-save sim-workload timing
sim-save: | build
	mkdir -p build/sim-save
	$(VERILATOR) --binary --timing --assert -j $(JOBS) --Mdir build/sim-save \
	    --top-module tb_save_host -Wno-PROCASSWIRE -Wno-fatal -Wno-PINMISSING -Wno-TIMESCALEMOD \
	    sys/hps_io.sv rtl/guardian_loader.sv rtl/guardian_save.sv tests/tb_save_host.sv >build/sim-save/build.log 2>&1 || \
	    { tail -40 build/sim-save/build.log; exit 1; }
	build/sim-save/Vtb_save_host

sim-workload: boot
	tests/run_mister.sh +slow_ddr +workload

timing:
	quartus_sta -t scripts/report_timing.tcl
	quartus_sta -t scripts/report_audio.tcl

.PHONY: sim-pack free-boot
loader: free-boot
free-boot: | build
	python3 scripts/free_boot.py
	python3 scripts/settings_disk.py

sim-pack: boot free-boot
	tests/run_mister.sh +free_boot

.PHONY: sim-direct sim-menu sim-menu-auto
sim-direct: boot free-boot
	tests/run_mister.sh +free_boot +direct
sim-menu: boot free-boot
	tests/run_mister.sh +free_boot +direct +menu_banks
sim-menu-auto: boot free-boot
	tests/run_mister.sh +free_boot +direct +menu_autoload +shortcut

.PHONY: auto-probe controller sim-controller
auto-probe: | build
	python3 scripts/auto_probe.py

controller: | build
	python3 scripts/controller.py

sim-controller: boot controller
	tests/run_game.sh +game=build/Catch.nds +frames=5 +press +check_catch

.PHONY: sim-states
sim-states: boot controller
	tests/run_game.sh +game=build/Catch.nds +frames=120 +check_state +check_catch +press

.PHONY: package
package: free-boot
	cp output_files/GuardianDS.rbf output_files/NDS.rbf
	python3 scripts/package.py

# Independent end-to-end checks at the DS card registers, Avalon pins, and
# both SDRAM chips. The 512 MiB tests use generated data only.
.PHONY: test-512 sim-cart512
test-512: test sim-cart512 build/tb_tail512 build/tb_cart512_ddr
	vvp build/tb_cart512_ddr
	vvp build/tb_tail512

build/tb_cart512_ddr: rtl/guardian_ddram.sv rtl/guardian_cart_map.sv tests/tb_cart512_ddr.sv | build
	$(IV) -s tb_cart512_ddr -o $@ $^

build/tb_tail512: tests/tb_tail512.sv rtl/guardian_cart_map.sv rtl/guardian_sdram.sv \
  tests/altddio_out.sv tests/sdram_chip_model.sv $(POCKET)/nds_cdc.sv \
  $(POCKET)/nds_sdram_bus.sv $(POCKET)/nds_sdram_mc.sv $(POCKET)/nds_x2b.sv | build
	$(IV) -s tb_tail512 -o $@ $^

CART_TEST := --binary --timing --assert -j $(JOBS) --top-module tb_cart512 \
  -Wno-fatal -Wno-TIMESCALEMOD vendor/GuardianSoul/rtl/ds/nds_dsp_add2.sv \
  vendor/GuardianSoul/rtl/ds/nds_cart.sv vendor/GuardianSoul/rtl/gpu3d/gpu3d_ram.sv \
  tests/tb_cart512.sv
sim-cart512: | build
	$(VERILATOR) $(CART_TEST) --Mdir build/sim-cart512
	build/sim-cart512/Vtb_cart512
	$(VERILATOR) $(CART_TEST) --Mdir build/sim-cart512-map "-GWITH_MAP=1'b1" rtl/guardian_cart_map.sv
	build/sim-cart512-map/Vtb_cart512

.PHONY: sim-stream512
sim-stream512: | build
	$(VERILATOR) --cc --exe --build -j $(JOBS) --top-module tb_stream512 \
	  --Mdir build/sim-stream512 -Wno-fatal rtl/guardian_loader.sv \
	  rtl/guardian_cart_map.sv tests/tb_stream512.sv tests/stream512.cpp
	build/sim-stream512/Vtb_stream512

.PHONY: audio-probe test-audio
audio-probe: | build
	python3 -B scripts/audio_probe.py

test-audio: audio overlay audio-probe audio-drift
	python3 -B scripts/generate_nds_audio_polyphase_fir.py build/fir-q15.hex
	cmp rtl/nds_audio_polyphase_q15.hex build/fir-q15.hex
	$(IV) -s tb_nds_audio_polyphase_fir -o build/tb_fir rtl/guardian_audio.sv tests/tb_nds_audio_polyphase_fir.sv
	vvp build/tb_fir +CAPTURE=build/fir.txt
	python3 -B scripts/analyze_nds_audio_fir_capture.py build/fir.txt
	sh tests/audio/reference.sh

build/tb_audio: rtl/guardian_audio.sv tests/tb_audio.sv rtl/nds_audio_polyphase_q15.hex | build
	$(IV) -s tb_audio -o $@ $(filter %.sv,$^)

.PHONY: audio-drift
audio-drift: | build
	$(VERILATOR) --binary --timing --assert -j $(JOBS) --Mdir build/drift \
	    --top-module tb_audio_drift -Wno-fatal rtl/guardian_audio.sv tests/audio/tb_audio_drift.sv >build/drift-compile.log 2>&1 || \
	    { tail -20 build/drift-compile.log; exit 1; }
	build/drift/Vtb_audio_drift

build/tb_video: rtl/guardian_overlay.sv
.PHONY: sim-sleep sim-cart-nand sim-nand-storage
sim-sleep: boot
	sh tests/run_sleep.sh
sim-cart-nand: | build
	$(VERILATOR) $(subst tb_cart512,tb_cart_nand,$(CART_TEST)) --Mdir build/sim-cart-nand
	build/sim-cart-nand/Vtb_cart_nand

build/tb_save_parity: rtl/guardian_save.sv tests/tb_save_parity.sv | build
	$(IV) -s tb_save_parity -o $@ $^
sim-nand-storage: | build
	$(VERILATOR) --binary --timing --assert -j $(JOBS) --top-module tb_nand_storage --Mdir build/sim-nand-storage \
	  -Wno-fatal -Wno-TIMESCALEMOD rtl/guardian_storage.sv rtl/guardian_save.sv rtl/guardian_ddram.sv tests/tb_nand_storage.sv
	build/sim-nand-storage/Vtb_nand_storage

.PHONY: sim-rtc-edit sim-nand-game
sim-rtc-edit: | build
	$(VERILATOR) --binary --timing --assert -j $(JOBS) --top-module tb_rtc_edit --Mdir build/sim-rtc-edit \
	    -Wno-fatal -Wno-TIMESCALEMOD vendor/GuardianSoul/rtl/ds/nds_rtc.sv tests/tb_rtc_edit.sv
	build/sim-rtc-edit/Vtb_rtc_edit
sim-nand-game: boot
	sh tests/run_nand.sh
build/tb_profile: | free-boot

.PHONY: sim-profile
sim-profile: boot free-boot
	python3 -B tests/profile_probe/build.py
	python3 -B tests/profile_probe/simulate.py

.PHONY: bg-stride
bg-stride:
	sh tests/run_bg_stride.sh

.PHONY: sim-rotated-map
sim-rotated-map:
	sh tests/run_rotated_map.sh

.PHONY: sim-osd
sim-osd: | build
	$(VERILATOR) --cc --exe --build --x-initial 0 -j $(JOBS) --top-module osd \
	    -Wno-fatal --Mdir build/sim-osd sys/osd.v tests/osd_loading.cpp
	build/sim-osd/Vosd
