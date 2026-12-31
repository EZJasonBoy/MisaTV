#!/usr/bin/env bash
# 可选的 Intel / Monterey 构建。仅使用当前提交，不修改工作区或开发者的 Flutter SDK。
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"
[[ "$(uname -s)/$(uname -m)" == Darwin/x86_64 ]] || { echo '需要 Intel Mac' >&2; exit 1; }
[[ "$(xcodebuild -version | awk 'NR==1 {print int($2)}')" -ge 26 ]] || { echo '需要 Xcode 26+' >&2; exit 1; }
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir "$work/src"
git archive HEAD -- lib macos assets pubspec.yaml pubspec.lock tool/compile_android_cache.sh | tar -xf - -C "$work/src"
cd "$work"
fetch() {
  curl -fLsS --retry 3 --connect-timeout 30 "$1" -o "$2" || return 1
  printf '%s  %s\n' "$3" "$2" | shasum -a 256 -c -
}

# 3.47.9 的原生构建钩子默认以 macOS 13 为最低版本，需与 Xcode 工程的 12.0 对齐。
fetch https://storage.googleapis.com/flutter_infra_release/releases/stable/macos/flutter_macos_3.47.9-stable.zip \
  sdk.zip 0dc38b4038a0b002a6258696a5b327a58473c175c9e334b9f329ef7d79a4fdcd
unzip -q sdk.zip
rm sdk.zip
native=flutter/packages/flutter_tools/lib/src/isolated/native_assets/macos/native_assets.dart
grep -q '^const targetMacOSVersion = 13;' "$native"
sed -i '' 's/^const targetMacOSVersion = 13;/const targetMacOSVersion = 12;/' "$native"
rm -f flutter/bin/cache/flutter_tools.{snapshot,stamp}
export PATH="$work/flutter/bin:$PATH" FLUTTER_MACOS_ARM64_ONLY=false
flutter --version

# 仅在临时工程中指定 x86_64，并避开老款 Intel GPU 上 Impeller 首帧卡住的问题。
cd src
project=macos/Runner.xcodeproj/project.pbxproj
[[ "$(grep -c 'MACOSX_DEPLOYMENT_TARGET = 12.0;' "$project")" -eq 3 ]]
sed -i '' '/MACOSX_DEPLOYMENT_TARGET = 12.0;/a\
				ARCHS = x86_64;\
				EXCLUDED_ARCHS = arm64;
' "$project"
/usr/libexec/PlistBuddy -c 'Add :FLTEnableImpeller bool false' macos/Runner/Info.plist
flutter pub get
flutter build macos --release --no-pub
app="$work/kniephos.app"
ditto build/macos/Build/Products/Release/kniephos.app "$app"
test -x "$app/Contents/MacOS/kniephos"
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")
assets="$app/Contents/Frameworks/App.framework/Versions/A/Resources/flutter_assets"
grep -q macos_x64 "$assets/NativeAssetsManifest.json"

# 只打包已验证的 x64 运行时，保留上游许可。不引入 Homebrew 或开发机上的运行时。
cd "$work"
rt="$app/Contents/Resources/runtime"
mkdir -p java node "$rt"/{node/bin,d2j,libs}
fetch https://github.com/adoptium/temurin17-binaries/releases/download/jdk-17.0.21.1%2B2/OpenJDK17U-jre_x64_mac_hotspot_17.0.21.1_2.tar.gz \
  java.tgz 5b92ba9954ca63470e896cb50acd17c94dc95d03208803617d04dc53ea2c845b
tar -xzf java.tgz -C java
ditto java/*/Contents/Home "$rt/jre"
fetch https://nodejs.org/dist/v22.22.2/node-v22.22.2-darwin-x64.tar.gz \
  node.tgz 12a6abb9c2902cf48a21120da13f87fde1ed1b71a13330712949e8db818708ba
tar -xzf node.tgz -C node --strip-components=1
cp node/bin/node "$rt/node/bin/"
cp node/LICENSE "$rt/node/"
fetch https://github.com/pxb1988/dex2jar/releases/download/v2.4/dex-tools-v2.4.zip \
  dex.zip ee7c45eb3c1d2474a6145d8d447e651a736a22d9664b6d3d3be5a5a817dda23a
unzip -q dex.zip 'dex-tools-v2.4/lib/*.jar' -d dex
cp dex/dex-tools-v2.4/lib/*.jar "$rt/d2j/"
while read -r sha path; do
  jar="$rt/libs/$(basename "$path")"
  fetch "https://repo.maven.apache.org/maven2/$path" "$jar" "$sha" ||
    fetch "https://repo1.maven.org/maven2/$path" "$jar" "$sha" ||
    fetch "https://maven.aliyun.com/repository/public/$path" "$jar" "$sha"
done <<'LIBS'
2570fab55515cbf881d7a4ceef49fc515490bc027057e666776a2832465aeca0 com/squareup/okhttp3/okhttp/3.14.9/okhttp-3.14.9.jar
19a7ff48d86d3cf4497f7f250fbf295f430c13a528dd5b7b203f821802b886ad com/squareup/okio/okio/1.17.5/okio-1.17.5.jar
4241c14a7727c34feea6507ec801318a3d4a90f070e4525681079fb94ee4c593 com/google/code/gson/gson/2.10.1/gson-2.10.1.jar
f60b33b38e9d7ac93eaaa68a6c70f706bb99036494b2e2add2bfee11d09ac6f5 org/jsoup/jsoup/1.17.2/jsoup-1.17.2.jar
518080049ba83181914419d11a25d9bc9833a2d729b6a6e7469fa52851356da8 org/json/json/20180813/json-20180813.jar
a12578dde1ba00bd9b816d388a0b879928d00bab3c83c240f7013bf4196c579a org/slf4j/slf4j-api/2.0.16/slf4j-api-2.0.16.jar
effc32018658bea09d1e08c7d1060ccad46c086960f583d07dd7ffe9c1172a47 org/slf4j/slf4j-simple/2.0.16/slf4j-simple-2.0.16.jar
add5915e6acfc6ab5836e1fd8a5e21c6488536a8c1f21f386eeb3bf280b702d7 org/bouncycastle/bcprov-jdk18on/1.78.1/bcprov-jdk18on-1.78.1.jar
6dc7464e3803648d3ff18a7359bab6adf079fcd8495b18991f6f5edcb8ac6e3b org/xerial/sqlite-jdbc/3.46.1.0/sqlite-jdbc-3.46.1.0.jar
LIBS

# 仅编译时使用两个固定版本的依赖，运行时仍由应用按需安装完整的 ARM 桥。
for name in unidbg-android unidbg-api; do
  curl -fLsS --retry 3 --connect-timeout 30 \
    "https://repo.maven.apache.org/maven2/com/github/zhkl0228/$name/0.9.9/$name-0.9.9.jar" \
    -o "$work/$name-0.9.9.jar"
done
bash src/tool/compile_android_cache.sh src "$work" "$rt"

"$rt/node/bin/node" --version
"$rt/jre/bin/java" -cp "$rt/d2j/*" com.googlecode.dex2jar.tools.Dex2jarCmd --help
"$rt/jre/bin/java" --dry-run -cp "$assets/assets/jvm/*:$rt/libs/*:$rt/d2j/*" SpiderHost

# 主程序、插件、Flutter 原生资源和随包可执行文件必须都能在 Monterey 上加载。
find "$app/Contents" -type f -print0 | while IFS= read -r -d '' binary; do
  if file -b "$binary" | grep -q 'Mach-O'; then
    lipo "$binary" -verify_arch x86_64
    minimum=$(otool -arch x86_64 -l "$binary" | awk '
      $1=="cmd" { cmd=$2 }
      (cmd=="LC_BUILD_VERSION" && $1=="minos") ||
      (cmd=="LC_VERSION_MIN_MACOSX" && $1=="version") {print $2}')
    echo "$binary: macOS $minimum"
    [[ "$minimum" =~ ^[0-9]+[.][0-9]+([.][0-9]+)?$ ]] || exit 1
    awk -F. '{exit !($1 < 12 || ($1 == 12 && $2 == 0 && $3+0 == 0))}' <<< "$minimum"
  fi
done
codesign --force --sign - --entitlements src/macos/Runner/Release.entitlements "$app"
codesign --verify --strict --verbose=2 "$app"
mkdir -p "$root/build"
out="$root/build/MisaTV-$version-macos-x86_64.zip"
ditto -c -k --sequesterRsrc --keepParent "$app" "$out"
shasum -a 256 "$out"
