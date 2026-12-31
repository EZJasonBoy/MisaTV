import unittest

from tool.build_website import RELEASES, ROOT, render


SUFFIXES = ("windows-x64.zip", "macos-arm64.zip", "android-arm64.apk",
            "TV-arm64.apk", "TV32-armeabi-v7a.apk")


def package(suffix, version="2.3.4"):
    name = f"MisaTV-{version}-{suffix}"
    return dict(name=name, browser_download_url=f"{RELEASES}/download/v2.3.4/{name}",
                state="uploaded", size=1234)


class WebsiteReleaseTest(unittest.TestCase):
    def setUp(self):
        self.template = (ROOT / "website/index.html").read_text(encoding="utf-8")
        self.release = dict(tag_name="v2.3.4", draft=False, prerelease=False,
                            assets=[package(suffix) for suffix in SUFFIXES])

    def test_downloads_and_badge_follow_latest(self):
        html = render(self.template, self.release)
        self.assertIn("v2.3.4 正式版", html)
        self.assertIn(f"{RELEASES}/tag/v2.3.4", html)
        self.assertEqual(html.count(f"{RELEASES}/download/"), 5)
        for asset in self.release["assets"]:
            self.assertIn(asset["browser_download_url"], html)

    def test_missing_or_incomplete_assets_link_to_release(self):
        assets = self.release["assets"]
        assets.pop()
        assets.append(package("TV32-armeabi-v7a.apk", "2.3.3"))
        assets.append(package("macos-x64.zip"))
        assets[0]["state"] = "starter"
        assets[1]["size"] = 0
        assets[2]["browser_download_url"] = "https://example.com/other.apk"
        html = render(self.template, self.release)
        self.assertEqual(html.count(f"{RELEASES}/tag/v2.3.4"), 5)
        self.assertEqual(html.count(f"{RELEASES}/download/"), 1)
        self.assertIn(assets[3]["browser_download_url"], html)
        self.assertNotIn("example.com", html)

    def test_rejects_invalid_releases(self):
        for change in (dict(draft=True), dict(prerelease=True), dict(tag_name="invalid")):
            with self.assertRaises(ValueError):
                render(self.template, {**self.release, **change})
