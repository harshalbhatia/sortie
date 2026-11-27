"""Build the static landing page. Downloads link to the latest GitHub release.

Pass --styles to also write style-<theme>.html previews from site/themes.
Set GITHUB_TOKEN to raise the GitHub API rate limit.
"""
from html import escape
from pathlib import Path
from urllib.parse import urlsplit
from urllib.request import Request, urlopen
import json
import os
import plistlib
import re
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
SITE = ROOT / "site"
OUTPUT = ROOT / "build" / "site"


def github_slug():
    slug = os.environ.get("GITHUB_REPOSITORY", "")
    if not slug:
        remote = subprocess.run(
            ["git", "remote", "get-url", "origin"], cwd=ROOT, text=True, capture_output=True
        ).stdout.strip()
        # Publish only a GitHub owner/repo pair, never credentials or a private clone URL.
        if remote.startswith("git@github.com:"):
            slug = remote.removeprefix("git@github.com:")
        elif urlsplit(remote).hostname == "github.com":
            slug = urlsplit(remote).path.lstrip("/")
        slug = slug.removesuffix(".git")
    if not re.fullmatch(r"[A-Za-z0-9-]+/[A-Za-z0-9_.-]+", slug):
        sys.exit("No GitHub repository found. Set GITHUB_REPOSITORY=owner/repo.")
    return slug


def latest_release(slug, name):
    request = Request("https://api.github.com/repos/" + slug + "/releases/latest",
                      headers={"Accept": "application/vnd.github+json", "User-Agent": "site-build"})
    if os.environ.get("GITHUB_TOKEN"):
        request.add_header("Authorization", "Bearer " + os.environ["GITHUB_TOKEN"])
    with urlopen(request, timeout=30) as response:
        release = json.load(response)
    asset = next((a for a in release["assets"] if a["name"] == name + ".zip"), None)
    if asset is None:
        sys.exit("The latest release " + release["tag_name"] + " has no " + name + ".zip asset.")
    return release, asset


def main():
    info = plistlib.loads((ROOT / "Info.plist").read_bytes())
    name = info["CFBundleName"]
    slug = github_slug()
    repo = "https://github.com/" + slug
    release, asset = latest_release(slug, name)
    OUTPUT.mkdir(parents=True, exist_ok=True)
    for filename in ("style.css", "gallery.js"):
        shutil.copy2(SITE / filename, OUTPUT / filename)
    shutil.copytree(SITE / "assets", OUTPUT / "assets", dirs_exist_ok=True)
    values = {
        "app": name,
        "version": release["tag_name"].removeprefix("v"),
        "macos": info["LSMinimumSystemVersion"].removesuffix(".0"),
        "nav_source": "GitHub",
        "source_label": "View on GitHub",
        "source_url": repo,
        "download_url": asset["browser_download_url"],
        "release_url": release["html_url"],
        "releases_url": repo + "/releases",
    }
    html = (SITE / "index.html").read_text()
    for key, value in values.items():
        html = html.replace("{{" + key + "}}", escape(value, quote=True))
    (OUTPUT / "index.html").write_text(html)
    print("Site ready at build/site/index.html")
    if "--styles" in sys.argv:
        # Preview pages for each alternate theme. Not linked from the main page.
        shutil.copytree(SITE / "themes", OUTPUT / "themes", dirs_exist_ok=True)
        for theme in sorted((SITE / "themes").glob("*.css")):
            link = '<link rel="stylesheet" href="themes/' + theme.name + '">'
            page = OUTPUT / ("style-" + theme.stem + ".html")
            page.write_text(html.replace('<link rel="stylesheet" href="style.css">', '<link rel="stylesheet" href="style.css">\n  ' + link, 1))
            print("Style preview at", page.relative_to(ROOT))


if __name__ == "__main__":
    main()
