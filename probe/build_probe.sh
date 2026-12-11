#!/bin/sh
set -e
cd /var/mobile/Documents/SiriBridge
TC=/usr/lib/apelin/toolchains/5e959eb7b8190449f555e1da/usr/bin
"$TC/clang" -target arm64e-apple-ios15.0 -arch arm64e -mios-version-min=15.0 -O2 \
  -isysroot ./sdk17 -I./src -dynamiclib -o SBProbe.dylib probe/SBProbe.m
/usr/bin/ldid -Ssrc/entitlements.plist SBProbe.dylib
ls -l SBProbe.dylib
echo PROBE_BUILD_OK