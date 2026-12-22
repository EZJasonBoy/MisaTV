"""TV release checks use in-memory library headers, without building an APK."""

from io import BytesIO
from pathlib import Path
import struct
from tempfile import TemporaryDirectory
import unittest
from zipfile import ZipFile

from tool.tv_apk import plan, verify, verify_badging
from tool import prepare_android_curl as curl


class TvApkTest(unittest.TestCase):
    def test_tv_manifest_after_merge(self):
        output = """package: name='com.kniephos.kniephos.tv' versionCode='20'
minSdkVersion:'24'
application: label='MisaTV' icon='res/icon.png' banner='res/banner.xml'
launchable-activity: name='com.kniephos.kniephos.MainActivity'
leanback-launchable-activity: name='com.kniephos.kniephos.MainActivity'
  uses-feature-not-required: name='android.hardware.faketouch'
  uses-feature-not-required: name='android.hardware.touchscreen'
  uses-feature-not-required: name='android.hardware.wifi'
  uses-feature-not-required: name='android.software.leanback'
"""
        verify_badging(output)
        verify_badging(output.replace("minSdkVersion", "sdkVersion"))
        for old, new in [
            ("kniephos.tv", "kniephos"),
            ("'24'", "'29'"),
            ("leanback-launchable-activity:", "other-activity:"),
            ("banner='res/banner.xml'", "banner=''"),
            ("uses-feature-not-required:", "uses-feature:"),
        ]:
            with self.subTest(old=old), self.assertRaises(ValueError):
                verify_badging(output.replace(old, new))

    def test_published_version_stays_arm64(self):
        current = "version: 1.7.0+19"
        name = "MisaTV-1.7.0-TV-arm64.apk"
        self.assertEqual([job["filename"] for job in plan(current)], [name])
        self.assertEqual(plan(current, "v1.7.0", [name]), [])

    def test_next_version_and_partial_release(self):
        future = "version: 1.7.1+20"
        a64, a32 = plan(future)
        self.assertEqual((a64["platform"], a64["python"]), ("android-arm64", "3.12"))
        self.assertEqual((a32["platform"], a32["python"]), ("android-arm", "3.11"))
        self.assertEqual(a32["filename"], "MisaTV-1.7.1-TV32-armeabi-v7a.apk")
        self.assertNotEqual(a32["artifact"], a64["artifact"])
        for first, second in [(a32, a64), (a64, a32)]:
            self.assertEqual(plan(future, "v1.7.1", [first["filename"]]), [second])
        with self.assertRaises(ValueError):
            plan(future, "v1.7.0")

    def test_curl_target_isolation(self):
        arm, arm64 = "armeabi-v7a", "arm64-v8a"
        self.assertNotEqual(curl.curl_build(arm), curl.curl_build(arm64))
        self.assertNotEqual(curl.mbed_install(arm), curl.mbed_install(arm64))
        for abi in (arm, arm64):
            opts = curl.android_cmake_common(Path("ndk"), Path("ninja"), abi)
            self.assertEqual(opts["ANDROID_ABI"], abi)
            self.assertEqual(opts["ANDROID_PLATFORM"], "android-24")

    def test_curl_elf_for_each_abi(self):
        # Minimal PIE with interpreter, load segment, DT_STRTAB and one DT_NEEDED.
        with TemporaryDirectory() as folder:
            file = Path(folder) / "libcurl.so"
            for abi, wide, machine, linker in [
                ("armeabi-v7a", False, 40, b"/system/bin/linker\0"),
                ("arm64-v8a", True, 183, b"/system/bin/linker64\0"),
            ]:
                data = bytearray(512)
                data[:6] = b"\x7fELF" + bytes([2 if wide else 1, 1])
                struct.pack_into("<HH", data, 16, 3, machine)
                struct.pack_into("<Q" if wide else "<I", data, 32 if wide else 28, 64)
                size = 56 if wide else 32
                struct.pack_into("<HH", data, 54 if wide else 42, size, 3)
                for i, (kind, offset, length) in enumerate(
                    [(1, 0, 512), (3, 256, len(linker)), (2, 320, 48)]
                ):
                    pos = 64 + size * i
                    if wide:
                        struct.pack_into("<IIQQQQQQ", data, pos, kind, 4, offset,
                                         4096 + offset, 0, length, length, 8)
                    else:
                        struct.pack_into("<IIIIIIII", data, pos, kind, offset,
                                         4096 + offset, 0, length, length, 4, 4)
                data[256:256+len(linker)] = linker
                struct.pack_into("<6Q" if wide else "<6I", data, 320, 5, 4096+400, 1, 1, 0, 0)
                data[400:409] = b"\0libc.so\0"
                file.write_bytes(data)
                info = curl.inspect_elf(file, abi)
                self.assertEqual(info["needed"], ["libc.so"])
                self.assertEqual(info["interpreter"], linker[:-1].decode())
                with self.assertRaises(SystemExit):
                    curl.inspect_elf(file, "armeabi-v7a" if wide else "arm64-v8a")
                data[256] = 0
                file.write_bytes(data)
                with self.assertRaises(SystemExit):
                    curl.inspect_elf(file, abi)

    def test_arm32_library_validation(self):
        abi = "armeabi-v7a"
        header = b"\x7fELF\x01\x01" + bytes(12) + b"\x28\x00"
        with ZipFile(BytesIO(), "w") as archive:
            for lib in ["app", "flutter", "curl", "fvp", "mdk", "ffmpeg",
                        "fastdev_quickjs_runtime", "chaquopy_java"]:
                archive.writestr(f"lib/{abi}/lib{lib}.so", header)
            with self.assertRaisesRegex(ValueError, "libpython3.11"):
                verify(archive, abi)
            archive.writestr(f"lib/{abi}/libpython3.11.so", header)
            verify(archive, abi)
            archive.writestr(f"lib/{abi}/libwrong.so", b"\x7fELF\x02\x01" + bytes(12) + b"\xb7\x00")
            with self.assertRaisesRegex(ValueError, "Wrong ELF"):
                verify(archive, abi)
        with ZipFile(BytesIO(), "w") as archive:
            archive.writestr("lib/arm64-v8a/libflutter.so", header)
            with self.assertRaisesRegex(ValueError, "Unexpected native"):
                verify(archive, abi)


if __name__ == "__main__":
    unittest.main()
