"""Plan per-ABI TV jobs and check native libraries and Android TV metadata."""

import json
import os
from pathlib import Path
import re
import sys
import zipfile


TARGETS = {
    "arm64-v8a": ("android-arm64", "3.12", "TV-arm64", "misatv-android-tv"),
    "armeabi-v7a": ("android-arm", "3.11", "TV32-armeabi-v7a", "misatv-android-tv32"),
}


def plan(pubspec, tag="", existing=()):
    match = re.search(r"^version:\s*(\d+\.\d+\.\d+)(?:\+\d+)?\s*$", pubspec, re.M)
    if not match:
        raise ValueError("Expected a numeric version in pubspec.yaml")
    version = match[1]
    if tag and tag.removeprefix("v") != version:
        raise ValueError(f"Release tag {tag!r} does not match pubspec {version}")
    jobs = []
    for abi, (platform, python, suffix, artifact) in TARGETS.items():
        # Do not retroactively add a compatibility APK to the published 1.7.0.
        if abi == "armeabi-v7a" and tuple(map(int, version.split("."))) <= (1, 7, 0):
            continue
        filename = f"MisaTV-{version}-{suffix}.apk"
        if filename not in existing:
            jobs.append(dict(abi=abi, platform=platform, python=python,
                             filename=filename, artifact=artifact))
    return jobs


def verify_badging(badging):
    """Check AAPT2 output from the final APK, after Gradle merges manifests."""
    if not re.search(r"^package: name='com\.kniephos\.kniephos\.tv'", badging, re.M):
        raise ValueError("Unexpected TV package name")
    # Different build-tools releases use sdkVersion or minSdkVersion.
    sdk = re.search(r"^(?:minSdkVersion|sdkVersion):'(\d+)'", badging, re.M)
    if not sdk or int(sdk[1]) != 24:
        raise ValueError("TV APK must retain minSdk 24")
    for kind in ("launchable-activity", "leanback-launchable-activity"):
        if not re.search(rf"^{kind}: name='com\.kniephos\.kniephos\.MainActivity'", badging, re.M):
            raise ValueError(f"Missing TV entry point: {kind}")
    if not re.search(r"^application: .*banner='[^']+'", badging, re.M):
        raise ValueError("Missing TV application banner")
    for feature in ("hardware.touchscreen", "hardware.faketouch", "hardware.wifi",
                    "software.leanback"):
        name = re.escape("android." + feature)
        if (not re.search(rf"^\s*uses-feature-not-required: name='{name}'", badging, re.M)
                or re.search(rf"^\s*uses-feature: name='{name}'", badging, re.M)):
            raise ValueError(f"TV feature must be optional: {feature}")


def verify(archive, abi):
    python = TARGETS[abi][1]
    required = {
        "libflutter.so", "libapp.so", "libcurl.so", f"libpython{python}.so",
        "libchaquopy_java.so", "libfastdev_quickjs_runtime.so",
        "libfvp.so", "libmdk.so", "libffmpeg.so",
    }
    # ELF class and e_machine distinguish ARM32 and AArch64, even if a file
    # was accidentally copied into a directory bearing the other ABI's name.
    elf_class, machine = {"armeabi-v7a": (1, 40), "arm64-v8a": (2, 183)}[abi]
    for name in archive.namelist():
        if not name.startswith("lib/") or not name.endswith(".so"):
            continue
        if not name.startswith(f"lib/{abi}/"):
            raise ValueError(f"Unexpected native library: {name}")
        with archive.open(name) as lib:
            header = lib.read(20)
        if (len(header) != 20 or header[:6] != b"\x7fELF" + bytes([elf_class, 1])
                or int.from_bytes(header[18:20], "little") != machine):
            raise ValueError(f"Wrong ELF architecture: {name}")
        required.discard(name.split("/", 2)[2])
    if required:
        raise ValueError(f"Missing libraries for {abi}: {sorted(required)}")


if __name__ == "__main__":
    if sys.argv[1:] == ["plan"]:
        assets = json.loads(os.environ.get("EXISTING") or "[]") or []
        targets = plan(Path("pubspec.yaml").read_text(encoding="utf-8"),
                       os.environ.get("TAG", ""), assets)
        print("targets=" + json.dumps(targets))
    elif len(sys.argv) == 4 and sys.argv[1] == "verify":
        with zipfile.ZipFile(sys.argv[3]) as apk:
            verify(apk, sys.argv[2])
    elif sys.argv[1:] == ["badging"]:
        verify_badging(sys.stdin.read())
    else:
        sys.exit("Usage: tv_apk.py plan | verify ABI FILE | badging < aapt2-output")
