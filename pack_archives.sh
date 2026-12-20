#!/bin/zsh
set -euo pipefail

# One-time optimizer: packs cold .app bundles and AppSupport folders on an external drive
# into single-file LZFSE Apple Archives (.aar) so even the VERY FIRST launch extracts at full sequential drive speed.

if [ $# -lt 1 ]; then
  echo "Usage: $0 /Volumes/<DriveName>"
  exit 1
fi
DRIVE="$1"

EXCLUDES=(
  -exclude-type spbc
  -exclude-name Cache
  -exclude-name "Code Cache"
  -exclude-name GPUCache
  -exclude-name GraphiteDawnCache
  -exclude-name DawnWebGPUCache
  -exclude-name DawnGraphiteCache
  -exclude-name ShaderCache
  -exclude-name GrShaderCache
  -exclude-name Crashpad
  -exclude-name blob_storage
  -exclude-name CacheStorage
  -exclude-name "Shared Dictionary"
  -exclude-name notification-icons
  -exclude-name crashes
  -exclude-name CachedData
  -exclude-name CachedExtensionVSIXs
  -exclude-path phoenix/media
  -exclude-path phoenix/logs
  -exclude-path logs
)

pack_dir() {
  local src="$1"
  local excl="${2:-no}"
  local aar="${src}.aar"
  if [ ! -d "$src" ]; then return 0; fi
  if [ -f "$aar" ]; then
    echo "SKIP (already packed): $aar"
    return 0
  fi
  echo ">>> Packing $src -> $aar"
  if [ "$excl" = "yes" ]; then
    aa archive -d "$src" -o "${aar}.tmp" -a lzfse -b 4m -t 8 "${EXCLUDES[@]}"
  else
    aa archive -d "$src" -o "${aar}.tmp" -a lzfse -b 4m -t 8 -exclude-type spbc
  fi
  mv "${aar}.tmp" "$aar"
  echo "OK: $(ls -lh "$aar" | awk '{print $5}')  $aar"
}

for app in "$DRIVE"/Applications/*.app; do
  [ -d "$app" ] && pack_dir "$app" no
done

for d in "$DRIVE"/AppSupport/*; do
  [ -d "$d" ] && pack_dir "$d" yes
done
