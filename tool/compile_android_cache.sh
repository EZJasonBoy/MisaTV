#!/usr/bin/env bash
# Compiled against the same unidbg ABI as ArmBridgeRuntime. Requires JDK 17+.
set -euo pipefail
src="$1/assets/jvm/src/android-cache"
deps="$2"
out="$3/android-cache"
android="$deps/unidbg-android-0.9.9.jar"
api="$deps/unidbg-api-0.9.9.jar"
printf '%s  %s\n' \
  ce52ddda7772ac79adb4606dbaf0a65c53c41af96e73299a98eadec608f270fc "$android" \
  422a2d93c4f22de8436867415fc34bdacbdc62de351b828a0672651344c46efe "$api" | shasum -a 256 -c -
mkdir -p "$out"
javac --release 17 -proc:none -cp "$android:$api" -d "$out" "$src"/{GuestCache,StringObject}.java
cp "$src"/{LICENSE,NOTICE} "$out/"
