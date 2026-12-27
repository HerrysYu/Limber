#!/bin/zsh
# 编译，打成 dist/顺手.app，用固定的证书签名。
#
# 用法：scripts/pack.sh [证书名字里的几个字]
#
# 证书要固定：系统按签名认应用，签名一变就当成新的，辅助功能、录屏、麦克风都得重给。
# 选过一次就记在 .signing 里，不进仓库。以后直接跑，不用再写。
set -euo pipefail
cd "${0:A:h}/.."

all=$(security find-identity -v -p codesigning | grep '"' || true)
want="${1:-$(cat .signing 2>/dev/null || true)}"
found=$(print -r -- "$all" | grep -F -- "$want" || true)
count=$(print -r -- "$found" | grep -c '"' || true)
if [[ "$count" != 1 ]]; then
  print -u2 "要刚好认出一张签名证书，现在对上了 $count 张。这台 Mac 上有："
  print -ru2 -- "$all"
  print -u2 "挑一张，把名字里独有的几个字写在后面，例如：scripts/pack.sh ABCDE12345"
  exit 1
fi
identity=$(print -r -- "$found" | awk '{print $2}')

swift build -c release --arch arm64 --product Limber \
  -Xlinker -rpath -Xlinker '@executable_path/../Frameworks'
app="dist/顺手.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Frameworks"
main="$app/Contents/MacOS/Limber"
cp "$(swift build -c release --arch arm64 --show-bin-path)/Limber" "$main"
cp scripts/Info.plist "$app/Contents/Info.plist"
plutil -lint -s "$app/Contents/Info.plist"

webrtc_source=$(find .build/artifacts -type d -path '*/WebRTC.xcframework/macos-*/WebRTC.framework' -print -quit)
if [[ -z "$webrtc_source" ]]; then
  print -u2 "找不到 WebRTC 的 macOS framework。"
  exit 1
fi
webrtc="$app/Contents/Frameworks/WebRTC.framework"
ditto "$webrtc_source" "$webrtc"
webrtc_binary="$webrtc/Versions/Current/WebRTC"
webrtc_archs=$(lipo -archs "$webrtc_binary")
if [[ "$webrtc_archs" != arm64 ]]; then
  if ! print -r -- "$webrtc_archs" | tr ' ' '\n' | grep -Fxq arm64; then
    print -u2 "WebRTC.framework 没有 arm64 架构。"
    exit 1
  fi
  thin_binary="$webrtc/Versions/Current/WebRTC.arm64"
  lipo -thin arm64 "$webrtc_binary" -output "$thin_binary"
  chmod 755 "$thin_binary"
  mv -f "$thin_binary" "$webrtc_binary"
fi

if [[ "$(lipo -archs "$main")" != arm64 ]]; then
  print -u2 "主程序不是 arm64 单架构。"
  exit 1
fi
if [[ "$(lipo -archs "$webrtc/WebRTC")" != arm64 ]]; then
  print -u2 "WebRTC.framework 不是 arm64 单架构。"
  exit 1
fi
if ! otool -L "$main" | grep -Fq '@rpath/WebRTC.framework/WebRTC'; then
  print -u2 "主程序没有 WebRTC 动态依赖。"
  exit 1
fi
if ! otool -l "$main" | awk '$1 == "cmd" && $2 == "LC_RPATH" { in_rpath = 1; next } in_rpath && $1 == "path" { if ($2 == "@executable_path/../Frameworks") found = 1; in_rpath = 0 } END { exit !found }'; then
  print -u2 "主程序找不到 Frameworks 运行路径。"
  exit 1
fi
if [[ ! -f "$app/Contents/Frameworks/WebRTC.framework/WebRTC" ]]; then
  print -u2 "app 里没有 WebRTC.framework。"
  exit 1
fi

# 不写任何 entitlement，也就没有 App Sandbox：沙盒里的应用控制不了别的应用。
codesign --force --timestamp=none --sign "$identity" "$webrtc"
codesign --force --timestamp=none --sign "$identity" "$app"
codesign --verify --strict "$webrtc"
codesign --verify --strict "$app"
print -r -- "$identity" > .signing
print "打好了：$app（$(du -sh "$app" | cut -f1 | tr -d ' ')）"
