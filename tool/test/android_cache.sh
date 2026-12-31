#!/usr/bin/env bash
# Usage: bash tool/test/android_cache.sh /path/to/unidbg-jars
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
bash "$root/tool/compile_android_cache.sh" "$root" "$1" "$work"
classes="$work/android-cache"
javac --release 17 -cp "$classes" -d "$classes" "$root/tool/test/GuestCacheTest.java"
main=com.github.unidbg.linux.android.dvm.GuestCacheTest
parent="$work/cache parent"
mkdir "$parent"
touch "$parent/outside"
java -ea -cp "$classes" "$main"
for n in 1 2; do
  java -ea "-Dmisatv.androidCache=$parent" -cp "$classes" "$main" "$parent" > "$work/$n" &
  if [[ "$n" == 1 ]]; then first=$!; else second=$!; fi
done
wait "$first"
wait "$second"
test -s "$work/1" && test -s "$work/2" || exit 1
[[ "$(cat "$work/1")" != "$(cat "$work/2")" ]]
[[ ! -e "$(cat "$work/1")" && ! -e "$(cat "$work/2")" && -f "$parent/outside" ]]
echo 'Android cache mapping, isolation and cleanup passed'
