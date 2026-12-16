#!/bin/sh
# NDS4MiSTer v1.1.1. Independent performance choices are bisectable.
region=${NDS4MISTER_MKDS_REGION_FIX:-1}
# Preserve projected shadows by default, per the user's quality requirement.
shadows=${NDS4MISTER_MKDS_DROP_SHADOWS:-0}
case "$region" in 0|1) ;; *) echo "Invalid MKDS region choice" >&2; exit 2 ;; esac
case "$shadows" in 0|1) ;; *) echo "Invalid MKDS shadow choice" >&2; exit 2 ;; esac
case "${NDS4MISTER_MKDS_FRAME_WAIT:-1}" in
  1)
    if [ "$region" = 1 ]; then
      export NDS_GUEST_PATCH_MANIFEST=/media/fat/Scripts/.NDS/fmv/guest_catalog.json
      export NDS_GUEST_PATCH_SHA256=70bfc3a308294faae03e711409b8339a32a9ac8d7d2cd810cd4a1f1403e4c62c
    else
      export NDS_GUEST_PATCH_MANIFEST=/media/fat/Scripts/.NDS/fmv/guest_catalog_perf3.json
      export NDS_GUEST_PATCH_SHA256=6968db3066d3bc4509c67645444aa42bd258f3761a6e62903ccc5724451f2e18
    fi
    ;;
  0)
    export NDS_GUEST_PATCH_MANIFEST=/media/fat/Scripts/.NDS/fmv/guest_catalog_perf1.json
    export NDS_GUEST_PATCH_SHA256=01dfaee73b3b3310d746bef897ec2a8abddd7028eeb73c73490477025f8103fa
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
