"""TV release checks use in-memory library headers, without building an APK."""

from io import BytesIO
import unittest
from zipfile import ZipFile

from tool.tv_apk import plan, verify


class TvApkTest(unittest.TestCase):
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

    def test_arm32_library_validation(self):
        abi = "armeabi-v7a"
        header = b"\x7fELF\x01\x01" + bytes(12) + b"\x28\x00"
        with ZipFile(BytesIO(), "w") as archive:
            for lib in ["app", "flutter", "fvp", "mdk", "ffmpeg",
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
