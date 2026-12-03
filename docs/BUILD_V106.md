# Building the v1.0.6 runtime

The v1.0.6 tag contains the corresponding source for the retained ARM renderer,
launcher, host, guest patches and packet-memory driver. The FPGA source is
unchanged from the shipped core; no microcode or area experiment is included.
The release manifest records the original component build revisions and hashes.
`corresponding_source_revision` identifies the public source snapshot.

## ARM renderer

Use the ARM hard-float toolchain in `cmake/toolchains/arm-linux-gnueabihf.cmake`
and `tools/release/build_combined_renderer.sh`, with the minimal ARM FFmpeg
installation and compiler profile inputs documented by that script. The retained
build uses these additional environment settings:

```sh
export NDS_CULL_NORMAL_BUILD=ON
export NDS_MKDS_BATCH_TRIPLES_BUILD=ON
export NDS_NATIVE_SHADOW_SINGLE_LAYER_BUILD=OFF
export NDS_SHADOW_WEIGHTED_BANDS_BUILD=OFF
export NDS_GEOMETRY_POLICY_PADDING_BUILD=OFF
sh tools/release/build_combined_renderer.sh
arm-linux-gnueabihf-strip -o build-armhf/helper build-armhf/nds_hybrid_3d_service
```

The source retains runtime switches for bisecting performance behavior.
`tools/standalone_host/NDS.sh` selects the release defaults; normal native detail
and shadows remain enabled. Diagnostic timing and logic-marker builds stay off.

## Host and packet-memory driver

Build the host from `tools/standalone_host`:

```sh
arm-linux-gnueabihf-g++ -std=c++17 -O2 -Wall -Wextra -Werror -static \
  -mcpu=cortex-a9 -mfpu=neon -mfloat-abi=hard host.cpp -o nds_standalone_host
```

The packet-memory driver requires Linux **6.18.38-MiSTer**. Its source, build
script, input checksums and qualification record are in
`kernel/nds_mem_input_nc/`. Follow that directory's README to rebuild it.

## Distribution

The standalone ZIP contains the complete runtime, including licenses and a
SHA256 inventory. Downloader receives the same files through the validated
release feed; see [DOWNLOADER.md](DOWNLOADER.md). The public release reuses the
qualified binaries. Packaging changes only release notes and metadata.
