"""Render the standalone Pages site from the latest GitHub release metadata."""

import json
from pathlib import Path
import re
import shutil
import sys


ROOT = Path(__file__).resolve().parents[1]
RELEASES = "https://github.com/yagami-hue/MisaTV/releases"
BUTTON = re.compile(
    r'data-asset="(?P<suffix>[\w.-]+)"\s+href="' + re.escape(RELEASES) +
    r'/latest"><svg>.*?</svg>[^<]+</a>'
)


def render(html, release):
    tag = release["tag_name"]
    if release["draft"] or release["prerelease"] or not re.fullmatch(r"v?[0-9]+\.[0-9]+\.[0-9]+", tag):
        raise ValueError("Expected a stable MisaTV release")
    version = tag.removeprefix("v")
    assets = {
        asset["name"]: asset["browser_download_url"]
        for asset in release["assets"]
        if asset["state"] == "uploaded" and asset["size"] > 0
    }

    def button(match):
        suffix = match["suffix"]
        name = f"MisaTV-{version}-{suffix}"
        url = f"{RELEASES}/download/{tag}/{name}"
        # A published release can precede the platform builds. Never borrow an
        # older release's package or guess an unverified download URL.
        if assets.get(name) == url:
            return match[0].replace(f"{RELEASES}/latest", url)
        label = {"TV-arm64.apk": "64 位发布页", "TV32-armeabi-v7a.apk": "32 位发布页"}.get(
            suffix, "查看发布页"
        )
        print(f"{name} unavailable, linking to the release page")
        return (
            f'data-asset="{suffix}" href="{RELEASES}/tag/{tag}" '
            'title="安装包尚未就绪，查看发布页"><svg><use href="#i-external"/></svg>'
            f'{label}</a>'
        )

    html, count = BUTTON.subn(button, html)
    if count != html.count("data-asset=") or not count or html.count("最新正式版") != 1:
        raise ValueError("Unexpected release badge or package button markup")
    return html.replace("最新正式版", f"v{version} 正式版").replace(
        f"{RELEASES}/latest", f"{RELEASES}/tag/{tag}"
    )


def build(release_file):
    source = ROOT / "website"
    output = ROOT / "dist" / "website"
    release = json.loads(release_file.read_text(encoding="utf-8-sig"))
    html = render((source / "index.html").read_text(encoding="utf-8"), release)
    output.mkdir(parents=True, exist_ok=True)
    shutil.copytree(source / "assets", output / "assets", dirs_exist_ok=True)
    for name in ("site.js", "site.css"):
        shutil.copyfile(source / name, output / name)
    (output / "index.html").write_text(html, encoding="utf-8")
    print(f"Built dist/website for {release['tag_name']}")


if __name__ == "__main__":
    build(Path(sys.argv[1]))
