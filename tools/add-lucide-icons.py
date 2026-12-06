#!/usr/bin/env python3
"""Add Lucide icons to Sources/Theme/icons.xcassets from the official package.

Every PDF in the catalog was rendered by cairosvg from the official 24x24
SVG at 18x18 pt (72 dpi): content scaled by 0.75, stroke 2 -> 1.5. Rendering
`pin` this way reproduces the PDF already in the repository byte for byte in
its content stream, so icons added here match the existing 73.

Usage:
    tools/add-lucide-icons.py map-pin vibrate hand

Requires: python3 with cairosvg (cairo 1.18), npm (to fetch lucide-static).
Writes <id>.imageset/{<id>.pdf,Contents.json} next to the existing icons and
prints the lucide-static version it used. Commit the result; the resource
bundle picks the catalog up on the next `pod install`.
"""
from __future__ import annotations

import json
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
CATALOG = ROOT / "Sources/Theme/icons.xcassets"
POINT_SIZE = 18  # pt; the whole catalog is 18x18


def fetch_icons(package_version: str = "latest") -> tuple[Path, str]:
    work = Path(tempfile.mkdtemp(prefix="lucide-static-"))
    archive = subprocess.run(
        ["npm", "pack", f"lucide-static@{package_version}", "--silent"],
        cwd=work, capture_output=True, text=True, check=True,
    ).stdout.strip().splitlines()[-1]
    subprocess.run(["tar", "-xzf", archive], cwd=work, check=True)
    package = work / "package"
    version = json.loads((package / "package.json").read_text())["version"]
    return package, version


def add(package: Path, icon_id: str) -> None:
    svg = package / "icons" / f"{icon_id}.svg"
    if not svg.is_file():
        sys.exit(f"lucide-static has no icon named {icon_id!r}")
    imageset = CATALOG / f"{icon_id}.imageset"
    imageset.mkdir(exist_ok=True)
    pdf = imageset / f"{icon_id}.pdf"
    import cairosvg  # imported lazily so --help works without it

    cairosvg.svg2pdf(url=str(svg), write_to=str(pdf), output_width=POINT_SIZE,
                     output_height=POINT_SIZE, scale=1.0, dpi=72)
    (imageset / "Contents.json").write_text(json.dumps({
        "images": [{"filename": pdf.name, "idiom": "universal"}],
        "info": {"author": "xcode", "version": 1},
        "properties": {"preserves-vector-representation": True},
    }, indent=2) + "\n")
    print(f"{icon_id}: {pdf.stat().st_size} bytes -> {pdf.relative_to(ROOT)}")


def main(argv: list[str]) -> None:
    if not argv or argv[0] in ("-h", "--help"):
        print(__doc__)
        return
    package, version = fetch_icons()
    print(f"lucide-static {version} (ISC)")
    for icon_id in argv:
        add(package, icon_id)


if __name__ == "__main__":
    main(sys.argv[1:])
