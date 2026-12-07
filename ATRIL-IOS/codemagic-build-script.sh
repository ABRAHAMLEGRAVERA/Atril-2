#!/usr/bin/env bash
# Build script that prints compiler ERRORS at the end of the log (so they are visible in the last 50 lines).
set -o pipefail
xcodebuild \
  -project ATRIL-IOS/ATRIL.xcodeproj \
  -scheme ATRIL \
  -configuration Release \
  -sdk iphoneos \
  -destination 'generic/platform=iOS' \
  -derivedDataPath build/DerivedData \
  CODE_SIGNING_ALLOWED=NO \
  build 2>&1 | tee build.log
STATUS=${PIPESTATUS[0]}
if [ "$STATUS" -ne 0 ]; then
  echo "=========== ERRORES DE COMPILACION ==========="
  grep -E "error:" -A4 build.log | head -100
fi
exit $STATUS
