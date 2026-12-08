#!/bin/bash
#
# set-local-build-number.sh
#
# Gives every archive made in Xcode on a Mac a new, higher build number, so an upload
# to TestFlight never reuses or falls below an earlier one.
#
# Runs as a pre-action of the Trio scheme's Archive action. It writes
# ConfigBuildNumber.xcconfig (ignored by git), which Config.xcconfig includes last,
# so it wins over APP_BUILD_NUMBER in Config.xcconfig and ConfigOverride.xcconfig.
#
# The number is the archive time in UTC as yyMMddHHmm, e.g. 2612082130 for
# 2026-12-08 21:30 UTC. It always increases, and it is far above the numbers
# GitHub builds have used. GitHub builds set their own number (latest TestFlight
# build + 1), so they skip this script.

if [ "$CI" = "true" ]; then
    echo "CI detected - GitHub builds set their own build number."
    exit 0
fi

root="${SRCROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
number=$(date -u +%y%m%d%H%M)

cat > "$root/ConfigBuildNumber.xcconfig" <<EOF
// Written by scripts/set-local-build-number.sh when archiving in Xcode. Do not commit.
APP_BUILD_NUMBER = $number
EOF

echo "Archive build number: $number"
