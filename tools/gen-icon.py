#!/usr/bin/env python3
"""Generate the iOS AppIcon.appiconset from the single source `logo.jpeg`.

Uses a single 1024x1024 universal icon (Xcode 14+ / iOS 17 single-size app icon).
Run `make icon` after editing logo.jpeg; `make icon-check` verifies the committed
icon is in sync with the source.
"""

from __future__ import annotations

import argparse
import json
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SOURCE = ROOT / "logo.jpeg"
CATALOG = ROOT / "ios" / "Pipe" / "Assets.xcassets"
APPICONSET = CATALOG / "AppIcon.appiconset"
ICON = APPICONSET / "icon-1024.png"
CONTENTS = APPICONSET / "Contents.json"

CONTENTS_JSON = {
    "images": [
        {"filename": "icon-1024.png", "idiom": "universal", "platform": "ios", "size": "1024x1024"}
    ],
    "info": {"author": "xcode", "version": 1},
}
CATALOG_CONTENTS = {"info": {"author": "xcode", "version": 1}}


def render_icon(dest: Path) -> None:
    dest.parent.mkdir(parents=True, exist_ok=True)
    subprocess.run(
        ["sips", "-z", "1024", "1024", "-s", "format", "png", str(SOURCE), "--out", str(dest)],
        check=True, capture_output=True,
    )


def generate() -> None:
    if not SOURCE.exists():
        sys.exit(f"{SOURCE}: source logo not found")
    CATALOG.mkdir(parents=True, exist_ok=True)
    (CATALOG / "Contents.json").write_text(json.dumps(CATALOG_CONTENTS, indent=2) + "\n")
    APPICONSET.mkdir(parents=True, exist_ok=True)
    render_icon(ICON)
    CONTENTS.write_text(json.dumps(CONTENTS_JSON, indent=2) + "\n")
    print(f"generated {ICON.relative_to(ROOT)}")


def check() -> None:
    with tempfile.TemporaryDirectory() as td:
        tmp = Path(td) / "icon-1024.png"
        render_icon(tmp)
        if not ICON.exists() or ICON.read_bytes() != tmp.read_bytes():
            sys.exit("AppIcon is out of sync with logo.jpeg — run `make icon`.")
        if not CONTENTS.exists() or json.loads(CONTENTS.read_text()) != CONTENTS_JSON:
            sys.exit("AppIcon Contents.json is out of sync — run `make icon`.")
    print("AppIcon in sync with logo.jpeg")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true", help="verify committed icon matches logo.jpeg")
    args = parser.parse_args()
    if args.check:
        check()
    else:
        generate()


if __name__ == "__main__":
    main()
