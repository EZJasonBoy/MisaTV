#!/usr/bin/env python3
"""Build and stage the Android curl runtime used by CatVod JS spiders (ADR 003).

The JS spider `req()` bridge shells out to a real curl binary. Android 10+
cannot execute files from the app data directory, so the PIE curl executable is
renamed to ``libcurl.so`` and shipped through jniLibs: the package manager
extracts it to ``applicationInfo.nativeLibraryDir`` where exec is allowed.

This script is the A1 reproducible source build (no prebuilt third-party
binary is trusted):

* curl 8.24.0 source from curl.se (SHA-256 pinned);
* TLS backend mbedTLS 3.6.8 (3.6 LTS, statically linked, SHA-256 pinned);
* ABI arm64-v8a or armeabi-v7a, Android platform android-24, NDK 28.2.13676358;
* the produced PIE executable is validated for the requested ARM ABI and Android
  interpreter, then staged as
  ``android/app/src/main/jniLibs/<abi>/libcurl.so`` (main source set so
  both the full and TV flavors package it);
* the CA bundle and the two licenses are staged into
  ``assets/curl_runtime/`` together with a build manifest.

All downloads, sources and build intermediates live under
``.rtcache/android-curl/`` (git-ignored). Nothing large is committed.

Usage:
    python tool/prepare_android_curl.py
    python tool/prepare_android_curl.py --force
    python tool/prepare_android_curl.py --skip-build
    python tool/prepare_android_curl.py --sdk D:/APP/Sdk --ndk D:/APP/Sdk/ndk/28.2.13676358
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tarfile
import tempfile
import urllib.request
from datetime import datetime, timezone

ROOT = Path(__file__).resolve().parent.parent

# ---------------------------------------------------------------------------
# Pinned upstream inputs (versions / URLs / SHA-256)
# ---------------------------------------------------------------------------

CURL_VERSION = "8.24.0"
CURL_ARCHIVE = f"curl-{CURL_VERSION}.tar.xz"
CURL_SOURCE_DIR = f"curl-{CURL_VERSION}"
CURL_URLS = (
    f"https://curl.se/download/{CURL_ARCHIVE}",
    # curl 官方在 GitHub Release 也附带同源 tarball（字节一致，哈希固定校验）。
    f"https://github.com/curl/curl/releases/download/curl-8_24_0/{CURL_ARCHIVE}",
    f"https://gh-proxy.com/https://github.com/curl/curl/releases/download/"
    f"curl-8_24_0/{CURL_ARCHIVE}",
)
CURL_SHA256 = "fc2186817a3966cc99567da5d7284bcd5ed0538d654a634f666ebeeeebe4b174"

MBEDTLS_VERSION = "3.6.8"
# 官方 release tarball（含 framework/ 子目录与预生成文件；GitHub 自动 tag
# 归档不含 framework 子模块，CMake 会报错，不能用）。
MBEDTLS_ARCHIVE = f"mbedtls-{MBEDTLS_VERSION}.tar.bz2"
MBEDTLS_SOURCE_DIR = f"mbedtls-{MBEDTLS_VERSION}"
MBEDTLS_URLS = (
    f"https://github.com/Mbed-TLS/mbedtls/releases/download/"
    f"mbedtls-{MBEDTLS_VERSION}/{MBEDTLS_ARCHIVE}",
    f"https://gh-proxy.com/https://github.com/Mbed-TLS/mbedtls/releases/download/"
    f"mbedtls-{MBEDTLS_VERSION}/{MBEDTLS_ARCHIVE}",
    f"https://downloads.mbedtls.org/{MBEDTLS_ARCHIVE}",
)
MBEDTLS_SHA256 = "bc54b818e87f49c0b3281dd85d24adaede0e63b4e822e3fbd49c005a38b9595b"

# Pin the dated archive, so upstream CA rotations do not break clean builds.
CA_URL = "https://curl.se/ca/cacert-2026-12-03.pem"
CA_FILE = "cacert.pem"
CA_SHA256 = "e356a5219f234da64b8589947e3a6f1ed9fc0906358c8d354d804bf3c0ff2f12"
CA_FETCHED_DATE = "2026-12-20"

# ---------------------------------------------------------------------------
# Fixed Android toolchain target
# ---------------------------------------------------------------------------

# ELF class, e_machine, diagnostic name, Android interpreter.
TARGETS = {
    "arm64-v8a": (2, 183, "AArch64", "/system/bin/linker64"),
    "armeabi-v7a": (1, 40, "ARM", "/system/bin/linker"),
}
ANDROID_PLATFORM = "android-24"
NDK_VERSION = "28.2.13676358"
CMAKE_VERSION = "3.22.1"

# ADR 003 §16.8：libcurl.so 的 DT_NEEDED 只允许 Android 系统自带库。
# curl 与 mbedTLS 均为静态链接，产物不得依赖 libmbedtls*.so / libcurl*.so；
# 若未来 NDK/API24 arm64 稳定新增其他系统库，只能把系统库名加入此白名单，
# 并在 ADR 003 记录来源，禁止放行任何随包/自建共享库。
ALLOWED_NEEDED = frozenset({"libm.so", "libdl.so", "libc.so"})

CACHE_DIR = ROOT / ".rtcache" / "android-curl"
DOWNLOAD_DIR = CACHE_DIR / "downloads"
SOURCE_ROOT = CACHE_DIR / "src"
JNI_ROOT = ROOT / "android" / "app" / "src" / "main" / "jniLibs"
ASSET_DEST = ROOT / "assets" / "curl_runtime"


def mbed_install(abi: str) -> Path:
    return CACHE_DIR / "install" / abi / "mbedtls"


def curl_build(abi: str) -> Path:
    return CACHE_DIR / "build" / abi / "curl"


USER_AGENT = "MisaTV-Android-curl-builder"


# ---------------------------------------------------------------------------
# Small helpers
# ---------------------------------------------------------------------------

def log(message: str) -> None:
    print(f"[prepare-android-curl] {message}", flush=True)


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def fetch(urls: tuple[str, ...], name: str, expected_sha: str, force: bool) -> Path:
    """Download one pinned artifact atomically; reuse a verified cache file."""
    target = DOWNLOAD_DIR / name
    DOWNLOAD_DIR.mkdir(parents=True, exist_ok=True)
    if not force and target.is_file():
        actual = sha256_file(target)
        if actual == expected_sha:
            log(f"Using cached {name} ({target.stat().st_size} bytes)")
            return target
        log(f"Cached {name} failed SHA-256 verification; re-downloading")

    partial = target.with_name(target.name + ".part")
    failures: list[str] = []
    for url in urls:
        partial.unlink(missing_ok=True)
        log(f"Downloading {url}")
        request = urllib.request.Request(url, headers={"User-Agent": USER_AGENT})
        try:
            with urllib.request.urlopen(request, timeout=120) as response, partial.open(
                "wb"
            ) as output:
                shutil.copyfileobj(response, output, length=1024 * 1024)
        except Exception as error:  # noqa: BLE001 - collect every mirror failure
            failures.append(f"{url}: {error}")
            continue
        actual = sha256_file(partial)
        if actual != expected_sha:
            failures.append(
                f"{url}: SHA-256 mismatch expected={expected_sha} actual={actual}"
            )
            partial.unlink(missing_ok=True)
            continue
        os.replace(partial, target)
        log(f"Verified {name} sha256={actual}")
        return target

    partial.unlink(missing_ok=True)
    raise SystemExit(
        f"Download failed for {name}; tried:\n  - " + "\n  - ".join(failures)
    )


def extract_archive(archive: Path, destination: Path, expected_top: str) -> Path:
    """Extract under SOURCE_ROOT; archives already carry their top directory."""
    top = SOURCE_ROOT / expected_top
    if top.is_dir() and (top / "CMakeLists.txt").is_file():
        log(f"Using extracted source {top}")
        return top
    SOURCE_ROOT.mkdir(parents=True, exist_ok=True)
    log(f"Extracting {archive.name} -> {SOURCE_ROOT}")
    if archive.name.endswith(".tar.bz2"):
        mode = "r:bz2"
    elif archive.name.endswith(".tar.gz") or archive.name.endswith(".tgz"):
        mode = "r:gz"
    else:
        mode = "r:xz"
    with tarfile.open(archive, mode) as bundle:
        kwargs = {"filter": "data"} if sys.version_info >= (3, 12) else {}
        bundle.extractall(SOURCE_ROOT, **kwargs)
    if not top.is_dir():
        raise SystemExit(f"Archive {archive.name} did not produce {expected_top}")
    return top


def run_command(command: list[str | Path], *, cwd: Path | None = None) -> None:
    printable = " ".join(str(part) for part in command)
    log(f"+ {printable}")
    completed = subprocess.run([str(part) for part in command], cwd=cwd)
    if completed.returncode != 0:
        raise SystemExit(
            f"Command failed with exit code {completed.returncode}: {printable}"
        )


def capture_text(command: list[str | Path]) -> str:
    completed = subprocess.run(
        [str(part) for part in command],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        check=False,
    )
    if completed.returncode != 0:
        raise SystemExit(f"Command failed: {' '.join(map(str, command))}")
    return completed.stdout.strip()


# ---------------------------------------------------------------------------
# Toolchain discovery
# ---------------------------------------------------------------------------

def host_tool_tag() -> tuple[str, str]:
    if sys.platform.startswith("win"):
        return "windows-x86_64", ".exe"
    if sys.platform == "darwin":
        return "darwin-x86_64", ""
    return "linux-x86_64", ""


def discover_paths(args: argparse.Namespace) -> tuple[Path, Path, Path, Path]:
    """Return (sdk, ndk, cmake_exe, ninja_exe)."""
    _, exe_suffix = host_tool_tag()

    sdk: Path | None = Path(args.sdk) if args.sdk else None
    if sdk is None:
        for env_name in ("ANDROID_SDK_ROOT", "ANDROID_HOME"):
            value = os.environ.get(env_name)
            if value and Path(value).is_dir():
                sdk = Path(value)
                break
    if sdk is None:
        candidates = (
            Path("D:/APP/Sdk"),
            Path("/usr/local/lib/android/sdk"),
            Path.home() / "AppData" / "Local" / "Android" / "Sdk",
        )
        for candidate in candidates:
            if candidate.is_dir():
                sdk = candidate
                break
    if sdk is None or not sdk.is_dir():
        raise SystemExit(
            "Android SDK not found. Pass --sdk or set ANDROID_SDK_ROOT. "
            "CI installs it via the android-actions/setup-android step."
        )

    ndk: Path | None = Path(args.ndk) if args.ndk else None
    if ndk is None:
        env_ndk = os.environ.get("ANDROID_NDK_HOME") or os.environ.get(
            "ANDROID_NDK_ROOT"
        )
        if env_ndk and Path(env_ndk).is_dir():
            ndk = Path(env_ndk)
    if ndk is None:
        fixed = sdk / "ndk" / NDK_VERSION
        if fixed.is_dir():
            ndk = fixed
        else:
            ndk_root = sdk / "ndk"
            installed = sorted(p for p in ndk_root.glob("*") if p.is_dir()) if ndk_root.is_dir() else []
            if installed:
                ndk = installed[-1]
    if ndk is None or not (ndk / "build" / "cmake" / "android.toolchain.cmake").is_file():
        raise SystemExit(
            f"NDK {NDK_VERSION} not found under {sdk}. Install it with:\n"
            f'  sdkmanager "ndk;{NDK_VERSION}" "cmake;{CMAKE_VERSION}"'
        )

    cmake_exe = sdk / "cmake" / CMAKE_VERSION / "bin" / f"cmake{exe_suffix}"
    if not cmake_exe.is_file():
        on_path = shutil.which("cmake")
        if on_path:
            cmake_exe = Path(on_path)
        else:
            raise SystemExit(
                f"CMake {CMAKE_VERSION} not found under {sdk} and no cmake on PATH."
            )
    ninja_exe = sdk / "cmake" / CMAKE_VERSION / "bin" / f"ninja{exe_suffix}"
    if not ninja_exe.is_file():
        on_path = shutil.which("ninja")
        if on_path:
            ninja_exe = Path(on_path)
        else:
            raise SystemExit("Ninja not found next to the SDK CMake and not on PATH.")

    clang = (
        ndk
        / "toolchains"
        / "llvm"
        / "prebuilt"
        / host_tool_tag()[0]
        / "bin"
        / f"clang{exe_suffix}"
    )
    if not clang.is_file():
        raise SystemExit(f"NDK clang missing at {clang}")

    return sdk, ndk, cmake_exe, ninja_exe


def android_cmake_common(ndk: Path, ninja_exe: Path, abi: str) -> dict[str, str]:
    return {
        "CMAKE_TOOLCHAIN_FILE": str(ndk / "build" / "cmake" / "android.toolchain.cmake"),
        "CMAKE_MAKE_PROGRAM": str(ninja_exe),
        "ANDROID_ABI": abi,
        "ANDROID_PLATFORM": ANDROID_PLATFORM,
        "ANDROID_STL": "c++_static",
        "CMAKE_BUILD_TYPE": "Release",
    }


def cmake_configure_args(options: dict[str, str]) -> list[str]:
    args: list[str] = []
    for key, value in options.items():
        args.append(f"-D{key}={value}")
    return args


# ---------------------------------------------------------------------------
# Build steps
# ---------------------------------------------------------------------------

def build_mbedtls(
    cmake_exe: Path,
    ndk: Path,
    ninja_exe: Path,
    source: Path,
    force: bool,
    abi: str,
) -> None:
    build = CACHE_DIR / "build" / abi / "mbedtls"
    install = mbed_install(abi)
    if force:
        shutil.rmtree(build, ignore_errors=True)
        shutil.rmtree(install, ignore_errors=True)
    if (install / "lib" / "libmbedtls.a").is_file():
        log("Using existing installed static mbedTLS")
        return

    options = android_cmake_common(ndk, ninja_exe, abi)
    options.update(
        {
            "CMAKE_INSTALL_PREFIX": str(install),
            "ENABLE_PROGRAMS": "OFF",
            "ENABLE_TESTING": "OFF",
            "USE_STATIC_MBEDTLS_LIBRARY": "ON",
            "USE_SHARED_MBEDTLS_LIBRARY": "OFF",
            "MBEDTLS_FATAL_WARNINGS": "OFF",
            # GitHub/official tarball already ships generated sources.
            "GEN_FILES": "OFF",
        }
    )
    run_command(
        [cmake_exe, "-S", source, "-B", build, "-G", "Ninja"]
        + cmake_configure_args(options)
    )
    run_command([cmake_exe, "--build", build, "--parallel"])
    run_command([cmake_exe, "--install", build])
    for library in ("libmbedtls.a", "libmbedx509.a", "libmbedcrypto.a"):
        if not (install / "lib" / library).is_file():
            raise SystemExit(f"mbedTLS install did not produce lib/{library}")


def build_curl(
    cmake_exe: Path,
    ndk: Path,
    ninja_exe: Path,
    source: Path,
    force: bool,
    abi: str,
) -> Path:
    build = curl_build(abi)
    install = mbed_install(abi)
    if force:
        shutil.rmtree(build, ignore_errors=True)

    curl_exe_candidate = build / "src" / "curl"
    if not force and curl_exe_candidate.is_file():
        log(f"Using existing curl build output {curl_exe_candidate}")
        return curl_exe_candidate

    options = android_cmake_common(ndk, ninja_exe, abi)
    options.update(
        {
            # Static libcurl + static curl tool: the renamed executable must be
            # self-contained apart from Android system libraries.
            "BUILD_SHARED_LIBS": "OFF",
            "BUILD_STATIC_LIBS": "ON",
            "BUILD_STATIC_CURL": "ON",
            "BUILD_CURL_EXE": "ON",
            "BUILD_TESTING": "OFF",
            # TLS: mbedTLS only, explicit static library paths (bypass
            # pkg-config / config-package discovery).
            "CURL_ENABLE_SSL": "ON",
            "CURL_USE_OPENSSL": "OFF",
            "CURL_USE_MBEDTLS": "ON",
            "MBEDTLS_USE_STATIC_LIBS": "ON",
            "MBEDTLS_INCLUDE_DIR": str(install / "include"),
            "MBEDTLS_LIBRARY": str(install / "lib" / "libmbedtls.a"),
            "MBEDX509_LIBRARY": str(install / "lib" / "libmbedx509.a"),
            "MBEDCRYPTO_LIBRARY": str(install / "lib" / "libmbedcrypto.a"),
            # No optional compression / HTTP2 / SSH / PSL dependencies: keeps
            # the cross build hermetic and the binary small.
            "CURL_ZLIB": "OFF",
            "CURL_BROTLI": "OFF",
            "CURL_ZSTD": "OFF",
            "USE_NGHTTP2": "OFF",
            "CURL_USE_LIBPSL": "OFF",
            "CURL_USE_LIBSSH2": "OFF",
            # JS spiders only need HTTP/HTTPS through the curl bridge. Drop
            # unrelated protocols to shrink attack surface and size.
            "CURL_DISABLE_FTP": "ON",
            "CURL_DISABLE_FILE": "ON",
            "CURL_DISABLE_LDAP": "ON",
            "CURL_DISABLE_LDAPS": "ON",
            "CURL_DISABLE_DICT": "ON",
            "CURL_DISABLE_GOPHER": "ON",
            "CURL_DISABLE_IMAP": "ON",
            "CURL_DISABLE_POP3": "ON",
            "CURL_DISABLE_SMTP": "ON",
            "CURL_DISABLE_TFTP": "ON",
            "CURL_DISABLE_RTSP": "ON",
            "CURL_DISABLE_MQTT": "ON",
            "CURL_DISABLE_IPFS": "ON",
            "CURL_DISABLE_TELNET": "ON",
            "CURL_DISABLE_WEBSOCKETS": "ON",
        }
    )
    run_command(
        [cmake_exe, "-S", source, "-B", build, "-G", "Ninja"]
        + cmake_configure_args(options)
    )
    run_command([cmake_exe, "--build", build, "--parallel"])

    candidates = [build / "src" / "curl", build / "src" / "curl.exe"]
    for candidate in candidates:
        if candidate.is_file():
            return candidate
    raise SystemExit(
        f"curl build finished but executable not found under {build / 'src'}"
    )


# ---------------------------------------------------------------------------
# ELF validation (never execute the Android output on the Windows/Linux host)
# ---------------------------------------------------------------------------

def inspect_elf(path: Path, abi: str) -> dict[str, object]:
    elf_class, expected_machine, name, linker = TARGETS[abi]
    is64 = elf_class == 2
    data = path.read_bytes()
    if len(data) < 64 or data[:6] != b"\x7fELF" + bytes([elf_class, 1]):
        raise SystemExit(f"{path} has the wrong ELF class or byte order for {abi}")
    elf_type, machine = struct.unpack_from("<HH", data, 16)
    if machine != expected_machine or elf_type != 3:
        raise SystemExit(f"{path} must be {name} ET_DYN/PIE")
    phoff = struct.unpack_from("<Q" if is64 else "<I", data, 32 if is64 else 28)[0]
    phentsize, phnum = struct.unpack_from("<HH", data, 54 if is64 else 42)
    program = struct.Struct("<IIQQQQQQ" if is64 else "<IIIIIIII")
    entry = struct.Struct("<QQ" if is64 else "<II")
    if phentsize != program.size or phoff + phentsize * phnum > len(data):
        raise SystemExit(f"{path} has an invalid program-header table")

    loads: list[tuple[int, int, int]] = []
    interp: bytes | None = None
    dynamic: tuple[int, int] | None = None
    android_api: int | None = None
    for index in range(phnum):
        offset = phoff + index * phentsize
        header = program.unpack_from(data, offset)
        # In ELF32 p_flags follows p_memsz, in ELF64 it follows p_type.
        kind = header[0]
        file_offset, vaddr, _, file_size = header[2:6] if is64 else header[1:5]
        if file_size and file_offset + file_size > len(data):
            raise SystemExit(f"{path} has a truncated segment")
        if kind == 1:  # PT_LOAD
            loads.append((vaddr, file_offset, file_size))
        elif kind == 3:  # PT_INTERP
            interp = data[file_offset : file_offset + file_size].rstrip(b"\0")
        elif kind == 2:  # PT_DYNAMIC
            dynamic = (file_offset, file_size)
        elif kind == 4:  # PT_NOTE
            cursor = file_offset
            end = file_offset + file_size
            while cursor + 12 <= end:
                namesz, descsz, note_type = struct.unpack_from("<III", data, cursor)
                name_offset = cursor + 12
                note_name = data[name_offset : name_offset + namesz].rstrip(b"\0")
                desc_offset = (name_offset + namesz + 3) & ~3
                desc_end = desc_offset + descsz
                if desc_end > end:
                    break
                if note_name == b"Android" and note_type == 1 and descsz >= 4:
                    android_api = struct.unpack_from("<I", data, desc_offset)[0]
                cursor = (desc_end + 3) & ~3

    if interp != linker.encode("ascii"):
        raise SystemExit(f"Expected {linker} for {abi}, got {interp!r}")
    needed: list[str] = []
    if dynamic is not None:
        dyn_offset, dyn_size = dynamic
        tags: dict[int, int] = {}
        needed_values: list[int] = []
        for offset in range(dyn_offset, dyn_offset + dyn_size, entry.size):
            tag, value = entry.unpack_from(data, offset)
            if tag == 0:
                break
            tags[tag] = value
            if tag == 1:  # DT_NEEDED
                needed_values.append(value)
        strtab = tags.get(5)  # DT_STRTAB (virtual address)
        if strtab is not None:
            # Translate vaddr -> file offset via PT_LOAD segments.
            strtab_offset: int | None = None
            for vaddr, file_offset, file_size in loads:
                if vaddr <= strtab < vaddr + file_size:
                    strtab_offset = file_offset + strtab - vaddr
                    break
            if strtab_offset is not None:
                for value in needed_values:
                    end = data.index(b"\0", strtab_offset + value)
                    needed.append(data[strtab_offset + value : end].decode("ascii", "replace"))

    return {
        "elfClass": "ELF64" if is64 else "ELF32",
        "machine": name,
        "type": "ET_DYN",
        "interpreter": interp.decode("ascii", "replace") if interp else None,
        "androidNoteApi": android_api,
        "needed": needed,
        "bytes": len(data),
    }


# ---------------------------------------------------------------------------
# Staging
# ---------------------------------------------------------------------------

def atomic_write(destination_dir: Path, name: str, data: bytes, executable: bool) -> Path:
    destination_dir.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=".curl-stage-", dir=destination_dir.parent) as temp:
        output = Path(temp) / name
        output.write_bytes(data)
        if executable:
            output.chmod(0o755)
        final = destination_dir / name
        os.replace(output, final)
    return final


# ADR 003 §16.11：跨平台绝对路径检测（大小写不敏感）。
# 定宽负向后顾 (?<![A-Za-z]) 要求盘符字母前不能再是字母，避免把正常 URL
# `https://` 末尾的 `s:/` 误判成 `s:` 盘符；可命中 `D:/`、`D:\`、`c:\`，
# 以及 JSON 转义文本里的 `D:\\APP`（正则只看第一个反斜杠）。
_WIN_DRIVE_ABS_PATH_RE = re.compile(r"(?<![A-Za-z])[A-Za-z]:[\\/]", re.IGNORECASE)
# 用户目录特征统一小写匹配：macOS/Linux 正斜杠与 Windows 反斜杠两种形态。
_HOST_HOME_TOKENS = (
    "/users/",
    "/home/",
    "\\users\\",
)


def assert_public_manifest_clean(data: bytes) -> None:
    """ADR 003 §16.10/§16.11：入包 manifest 不得泄露主机构建路径 / 用户名。

    文本级保守断言：①Windows 盘符 + ``\\`` 或 ``/``（任意大小写）；
    ②``/Users/``、``/home/``、``\\Users\\`` 用户目录（任意大小写）；
    ③本机真实仓库根 / 用户主目录的原生与 POSIX 绝对路径（CI runner 同理）。
    注意 ``https://`` 不会命中盘符正则（``s`` 前仍是字母，被负向后顾挡住），
    相对路径 ``android/app/...`` 无冒号也不会命中。
    """
    text = data.decode("utf-8")
    lowered = text.lower()
    hits: set[str] = set()
    if _WIN_DRIVE_ABS_PATH_RE.search(text):
        hits.add("windows-drive-absolute-path(<letter>:\\ or <letter>:/)")
    for token in _HOST_HOME_TOKENS:
        if token in lowered:
            hits.add(token)
    # 防御纵深：本机真实仓库根 / 用户主目录（CI runner 路径同理不得入包）。
    for base in (ROOT, Path.home()):
        for candidate in (str(base), base.as_posix()):
            if candidate:
                if candidate in text:
                    hits.add(candidate)
                if candidate.lower() in lowered:
                    hits.add(candidate)
    if hits:
        raise SystemExit(
            "staged manifest.json leaks host-specific path token(s): "
            + ", ".join(repr(h) for h in sorted(hits))
        )


def stage_outputs(
    curl_exe: Path,
    ca_file: Path,
    curl_source: Path,
    mbed_source: Path,
    manifest: dict[str, object],
    abi: str,
) -> None:
    elf_info = inspect_elf(curl_exe, abi)
    needed = elf_info.get("needed")
    if not isinstance(needed, list) or not needed:
        raise SystemExit(
            f"curl ELF DT_NEEDED list is missing or unparsable: {needed!r}"
        )
    illegal_needed = [name for name in needed if name not in ALLOWED_NEEDED]
    if illegal_needed:
        raise SystemExit(
            "curl ELF DT_NEEDED contains non-whitelisted libraries "
            f"{illegal_needed}; allowed={sorted(ALLOWED_NEEDED)}. "
            "Static curl/mbedTLS linkage must not produce "
            "libcurl*.so/libmbedtls*.so or other packaged shared dependencies."
        )
    log(f"ELF DT_NEEDED whitelist passed: {needed}")
    curl_bytes = curl_exe.read_bytes()
    if CURL_VERSION.encode("ascii") not in curl_bytes:
        raise SystemExit("curl executable does not embed the expected curl version string")

    # 1) jniLibs (main source set: both full and tv flavors).
    staged_lib = atomic_write(JNI_ROOT / abi, "libcurl.so", curl_bytes, executable=True)
    lib_sha = sha256_file(staged_lib)
    log(f"Staged {staged_lib} ({staged_lib.stat().st_size} bytes, sha256={lib_sha})")

    # 2) Assets: CA bundle + licenses + manifest.
    ca_data = ca_file.read_bytes()
    if len(ca_data) < 1000 or b"BEGIN CERTIFICATE" not in ca_data:
        raise SystemExit("cacert.pem looks empty or invalid")
    atomic_write(ASSET_DEST, CA_FILE, ca_data, executable=False)

    curl_license = curl_source / "COPYING"
    mbed_license = mbed_source / "LICENSE"
    if not curl_license.is_file() or not mbed_license.is_file():
        raise SystemExit("Missing upstream license file(s) in extracted sources")
    atomic_write(ASSET_DEST, "LICENSE-curl.txt", curl_license.read_bytes(), False)
    atomic_write(ASSET_DEST, "LICENSE-mbedtls.txt", mbed_license.read_bytes(), False)

    manifest["libcurlSo"] = {
        "path": str(staged_lib.relative_to(ROOT)).replace(os.sep, "/"),
        "bytes": staged_lib.stat().st_size,
        "sha256": lib_sha,
        **elf_info,
    }
    manifest["assets"] = [
        {
            "name": CA_FILE,
            "bytes": len(ca_data),
            "sha256": sha256_file(ASSET_DEST / CA_FILE),
        },
        {
            "name": "LICENSE-curl.txt",
            "bytes": (ASSET_DEST / "LICENSE-curl.txt").stat().st_size,
            "sha256": sha256_file(ASSET_DEST / "LICENSE-curl.txt"),
        },
        {
            "name": "LICENSE-mbedtls.txt",
            "bytes": (ASSET_DEST / "LICENSE-mbedtls.txt").stat().st_size,
            "sha256": sha256_file(ASSET_DEST / "LICENSE-mbedtls.txt"),
        },
    ]
    manifest_bytes = (json.dumps(manifest, ensure_ascii=False, indent=2) + "\n").encode("utf-8")
    assert_public_manifest_clean(manifest_bytes)
    atomic_write(ASSET_DEST, "manifest.json", manifest_bytes, False)
    log(f"Staged assets under {ASSET_DEST}")


# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Build and stage the Android curl runtime for JS spiders."
    )
    parser.add_argument("--abi", choices=TARGETS, default="arm64-v8a")
    parser.add_argument(
        "--force",
        action="store_true",
        help="Re-download inputs and wipe/rebuild all build directories",
    )
    parser.add_argument(
        "--skip-build",
        action="store_true",
        help="Reuse an existing curl build output; only validate and re-stage",
    )
    parser.add_argument("--sdk", help="Android SDK root (defaults to ANDROID_SDK_ROOT/ANDROID_HOME)")
    parser.add_argument("--ndk", help=f"Android NDK root (defaults to SDK ndk/{NDK_VERSION})")
    return parser.parse_args()


def main() -> None:
    args = parse_args()
    abi = args.abi
    _sdk, ndk, cmake_exe, ninja_exe = discover_paths(args)
    log(f"NDK   : {ndk}")
    log(f"CMake : {cmake_exe}")
    log(f"Ninja : {ninja_exe}")

    curl_archive = fetch(CURL_URLS, CURL_ARCHIVE, CURL_SHA256, args.force)
    mbed_archive = fetch(MBEDTLS_URLS, MBEDTLS_ARCHIVE, MBEDTLS_SHA256, args.force)
    ca_file = fetch((CA_URL,), CA_FILE, CA_SHA256, args.force)

    curl_source = extract_archive(curl_archive, SOURCE_ROOT, CURL_SOURCE_DIR)
    mbed_source = extract_archive(mbed_archive, SOURCE_ROOT, MBEDTLS_SOURCE_DIR)

    if args.skip_build:
        curl_exe = curl_build(abi) / "src" / "curl"
        if not curl_exe.is_file():
            raise SystemExit(
                f"--skip-build needs an existing build output at {curl_exe}; "
                "run the script once without --skip-build."
            )
        log(f"Skip build; reusing {curl_exe}")
    else:
        build_mbedtls(cmake_exe, ndk, ninja_exe, mbed_source, args.force, abi)
        curl_exe = build_curl(cmake_exe, ndk, ninja_exe, curl_source, args.force, abi)

    cmake_version = capture_text([cmake_exe, "--version"]).splitlines()[0]
    # ADR 003 §16.10：入包 manifest 是随 APK 分发的公开制品，禁止包含主机构建
    # 环境字段（host 平台、ndk/cmake 绝对路径、用户名/盘符）。仅保留可复现所需
    # 的版本号、target、UTC 构建时间、依赖 URL/SHA 与产物 SHA/大小；stage 前还会
    # 再做一次文本级路径断言（assert_public_manifest_clean）。
    manifest: dict[str, object] = {
        "schemaVersion": 1,
        "builtAt": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "target": {"abi": abi, "androidPlatform": ANDROID_PLATFORM},
        "toolchain": {
            "ndkVersion": NDK_VERSION,
            "cmakeVersion": cmake_version,
        },
        "curl": {
            "version": CURL_VERSION,
            "source": CURL_URLS[0],
            "sha256": CURL_SHA256,
            "buildOptions": {
                "BUILD_SHARED_LIBS": "OFF",
                "BUILD_STATIC_CURL": "ON",
                "CURL_USE_MBEDTLS": "ON",
                "CURL_USE_OPENSSL": "OFF",
                "CURL_ZLIB": "OFF",
                "USE_NGHTTP2": "OFF",
                "CURL_USE_LIBPSL": "OFF",
                "CURL_USE_LIBSSH2": "OFF",
            },
        },
        "mbedtls": {
            "version": MBEDTLS_VERSION,
            "source": MBEDTLS_URLS[0],
            "sha256": MBEDTLS_SHA256,
            "linkage": "static",
        },
        "caBundle": {
            "source": CA_URL,
            "sha256": CA_SHA256,
            "fetchedDate": CA_FETCHED_DATE,
            "note": "Dated curl.se CA bundle, checked against the pinned SHA-256.",
        },
    }

    stage_outputs(curl_exe, ca_file, curl_source, mbed_source, manifest, abi)
    log(f"Android {abi} curl runtime staged successfully.")
    log(f"  assets: {ASSET_DEST}")


if __name__ == "__main__":
    main()
