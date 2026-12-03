#!/bin/sh
# NDS4MiSTer v1.0.6. Independent performance choices are bisectable.
region=${NDS4MISTER_MKDS_REGION_FIX:-1}
# Preserve projected shadows by default, per the user's quality requirement.
shadows=${NDS4MISTER_MKDS_DROP_SHADOWS:-0}
case "$region" in 0|1) ;; *) echo "Invalid MKDS region choice" >&2; exit 2 ;; esac
case "$shadows" in 0|1) ;; *) echo "Invalid MKDS shadow choice" >&2; exit 2 ;; esac
case "${NDS4MISTER_MKDS_FRAME_WAIT:-1}" in
  1)
    if [ "$region" = 1 ]; then
      export NDS_GUEST_PATCH_MANIFEST=/media/fat/Scripts/.NDS/fmv/guest_catalog.json
      export NDS_GUEST_PATCH_SHA256=ba3b9a8fceade5d4e07bac1821ece954ec7aed06209966dcd3fc65f95db329ab
    else
      export NDS_GUEST_PATCH_MANIFEST=/media/fat/Scripts/.NDS/fmv/guest_catalog_perf3.json
      export NDS_GUEST_PATCH_SHA256=73436b95a5546acf5b97a65f5db8218398f363986304ff6341c8d18db559eb18
    fi
    ;;
  0)
    export NDS_GUEST_PATCH_MANIFEST=/media/fat/Scripts/.NDS/fmv/guest_catalog_perf1.json
    export NDS_GUEST_PATCH_SHA256=b65fb6602ea34e2fd4722bfcb49f50293d5f778b02434504100afa142ad687f7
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
