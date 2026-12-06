#!/bin/sh
# NDS4MiSTer v1.0.8. Independent performance choices are bisectable.
region=${NDS4MISTER_MKDS_REGION_FIX:-1}
# Preserve projected shadows by default, per the user's quality requirement.
shadows=${NDS4MISTER_MKDS_DROP_SHADOWS:-0}
case "$region" in 0|1) ;; *) echo "Invalid MKDS region choice" >&2; exit 2 ;; esac
case "$shadows" in 0|1) ;; *) echo "Invalid MKDS shadow choice" >&2; exit 2 ;; esac
case "${NDS4MISTER_MKDS_FRAME_WAIT:-1}" in
  1)
    if [ "$region" = 1 ]; then
      export NDS_GUEST_PATCH_MANIFEST=/media/fat/Scripts/.NDS/fmv/guest_catalog.json
      export NDS_GUEST_PATCH_SHA256=989a3028cb1deb3f8517473077f2991a51f3a4cab21adc7e8a3ca11260191797
    else
      export NDS_GUEST_PATCH_MANIFEST=/media/fat/Scripts/.NDS/fmv/guest_catalog_perf3.json
      export NDS_GUEST_PATCH_SHA256=093fe06450630e4bdaf155776911fb68c9e39a6a57911f462ccde62822e87007
    fi
    ;;
  0)
    export NDS_GUEST_PATCH_MANIFEST=/media/fat/Scripts/.NDS/fmv/guest_catalog_perf1.json
    export NDS_GUEST_PATCH_SHA256=cd429415b0fd5c2fadc983e4dd50699ce7fd727d2a38fe3e141ca85bdfdfed91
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
