#!/bin/sh
# NDS4MiSTer v1.1.2. Independent performance choices are bisectable.
region=${NDS4MISTER_MKDS_REGION_FIX:-1}
# Preserve projected shadows by default, per the user's quality requirement.
shadows=${NDS4MISTER_MKDS_DROP_SHADOWS:-0}
case "$region" in 0|1) ;; *) echo "Invalid MKDS region choice" >&2; exit 2 ;; esac
case "$shadows" in 0|1) ;; *) echo "Invalid MKDS shadow choice" >&2; exit 2 ;; esac
case "${NDS4MISTER_MKDS_FRAME_WAIT:-1}" in
  1)
    if [ "$region" = 1 ]; then
      export NDS_GUEST_PATCH_MANIFEST=/media/fat/Scripts/.NDS/fmv/guest_catalog.json
      export NDS_GUEST_PATCH_SHA256=61fe7a4844c0d60c724ec9a7cbcbe431d7bc9e1e0afb7dd63b48c610e0d695d9
    else
      export NDS_GUEST_PATCH_MANIFEST=/media/fat/Scripts/.NDS/fmv/guest_catalog_perf3.json
      export NDS_GUEST_PATCH_SHA256=19d8b59e9b46ab3e81afcc679e865e87ceb585d42fa9bfee8aab9b1937b4a54d
    fi
    ;;
  0)
    export NDS_GUEST_PATCH_MANIFEST=/media/fat/Scripts/.NDS/fmv/guest_catalog_perf1.json
    export NDS_GUEST_PATCH_SHA256=b7759474b83a4e45621699943c02e2c4aac9280031883daf3080e6b954e43efa
    ;;
  *) echo "Invalid NDS4MISTER_MKDS_FRAME_WAIT (expected 0 or 1)" >&2; exit 2 ;;
esac
export NDS4MISTER_MKDS_B_BATCH_REGIONS="$region"
export NDS4MISTER_MKDS_DROP_SHADOWS="$shadows"
probe=${NDS4MISTER_POSITIONAL_DAMAGE_PROBE:-1}
case "$probe" in 0|1) ;; *) echo "Invalid positional damage probe choice" >&2; exit 2 ;; esac
export NDS4MISTER_POSITIONAL_DAMAGE_PROBE="$probe"
packet_nc=${NDS4MISTER_PACKET_NC:-1}
case "$packet_nc" in 0|1) ;; *) echo "Invalid packet memory choice" >&2; exit 2 ;; esac
export NDS4MISTER_PACKET_NC="$packet_nc"
export NDS_GUEST_PATCH_IDS=@catalog
export NDS_GUEST_PATCH_FALLBACK_FMV=1
exec python3 /media/fat/Scripts/.NDS/auto_movies.py "$@"
