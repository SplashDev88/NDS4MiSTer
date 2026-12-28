#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
mkdir -p build
python3 scripts/boot.py
for stage in map fit asm sta; do
    echo "$(date) $stage"
    set -- GuardianDS
    if [ "$stage" != sta ]; then set -- "$@" --write_settings_files=off; fi
    scripts/quartus-local.sh "$stage" "$@" >"build/$stage.log" 2>&1 || {
        grep -E '^Error|^Critical Warning|^Internal Error' "build/$stage.log" | head -20
        exit 1
    }
    tail -5 "build/$stage.log"
    if [ "$stage" = map ]; then
        python3 scripts/check_map.py >build/hierarchy.txt
    fi
done

cp output_files/GuardianDS.rbf output_files/NDS.rbf
