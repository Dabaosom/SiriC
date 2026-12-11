#!/bin/sh
# 把新构建的 dylib 打成正规 deb 并安装
# 关键：走 dpkg，安装时由 postinst 做 trustcache 登记，不再手丢文件
set -e

STAGE=/tmp/sbdeb
OUT=/var/mobile/Documents/SiriBridge/siribridge_1.8.197_iphoneos-arm64e.deb

rm -rf "$STAGE"
mkdir -p "$STAGE/DEBIAN"
mkdir -p "$STAGE/Library/MobileSubstrate/DynamicLibraries"

cp -f /var/mobile/Documents/SiriBridge/SiriBridge.dylib \
      "$STAGE/Library/MobileSubstrate/DynamicLibraries/SiriBridge.dylib"
cp -f /Library/MobileSubstrate/DynamicLibraries/SiriBridge.plist \
      "$STAGE/Library/MobileSubstrate/DynamicLibraries/SiriBridge.plist"
chmod 755 "$STAGE/Library/MobileSubstrate/DynamicLibraries/SiriBridge.dylib"
chmod 644 "$STAGE/Library/MobileSubstrate/DynamicLibraries/SiriBridge.plist"

cat > "$STAGE/DEBIAN/control" <<'EOF'
Package: com.doubao.siribridge
Name: SiriBridge
Version: 1.8.197
Architecture: iphoneos-arm64e
Maintainer: doubao
Author: doubao
Section: Tweaks
Depends: mobilesubstrate
Description: Siri AI bridge - automation task center (crash forensics)
EOF

cat > "$STAGE/DEBIAN/postinst" <<'EOF'
#!/bin/sh
# 安装后把 cdhash 登记进本次越狱的 trustcache
JB=$(ls -d /var/containers/Bundle/Application/.jbroot-* 2>/dev/null | head -1)
if [ -n "$JB" ]; then
  jbctl trustcache add "$JB/Library/MobileSubstrate/DynamicLibraries/SiriBridge.dylib" >/dev/null 2>&1 || true
fi
exit 0
EOF
chmod 755 "$STAGE/DEBIAN/postinst"

dpkg-deb -b "$STAGE" "$OUT"
ls -l "$OUT"
echo DEB_OK