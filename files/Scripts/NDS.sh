#!/bin/sh
# NDS4MiSTer v1.1.3. Independent performance choices are bisectable.
region=${NDS4MISTER_MKDS_REGION_FIX:-1}
# Preserve projected shadows by default, per the user's quality requirement.
shadows=${NDS4MISTER_MKDS_DROP_SHADOWS:-0}
case "$region" in 0|1) ;; *) echo "Invalid MKDS region choice" >&2; exit 2 ;; esac
case "$shadows" in 0|1) ;; *) echo "Invalid MKDS shadow choice" >&2; exit 2 ;; esac
case "${NDS4MISTER_MKDS_FRAME_WAIT:-1}" in
  1)
    if [ "$region" = 1 ]; then
      export NDS_GUEST_PATCH_MANIFEST=/media/fat/Scripts/.NDS/fmv/guest_catalog.json
      export NDS_GUEST_PATCH_SHA256=2ef7adf22cd0f8673c7fb2ecd7c95b4e71a7c9725beaeac787b77785c71f2126
    else
      export NDS_GUEST_PATCH_MANIFEST=/media/fat/Scripts/.NDS/fmv/guest_catalog_perf3.json
      export NDS_GUEST_PATCH_SHA256=077a922c9f684b41bdbce93e1ddc56a032c2ef8371592c2a0051edcb9cd8ca09
    fi
    ;;
  0)
    export NDS_GUEST_PATCH_MANIFEST=/media/fat/Scripts/.NDS/fmv/guest_catalog_perf1.json
    export NDS_GUEST_PATCH_SHA256=504ae95180e1137faa59a6a395c9e3a6f07f1999ced66adfe46b26ff5d6ab951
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
