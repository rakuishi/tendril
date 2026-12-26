#!/usr/bin/env python3
"""Google の Material Symbols（Rounded、Apache License 2.0）を、カスタム SF Symbol として取り込む。

使い方: scripts/import_icon.py <Material Symbols の名前> <アプリでの名前>
例:     scripts/import_icon.py graph_1 git.branch

SF Symbols と同じく、文字の太さに合わせて線の太さが変わるよう、太さごとの SVG を 1 つのテンプレートにまとめる。
"""
import json
import re
import sys
import urllib.request
from pathlib import Path

URL = "https://fonts.gstatic.com/s/i/short-term/release/materialsymbolsrounded/{name}/{variant}/24px.svg"
WEIGHTS = {"Regular": "default", "Medium": "wght500", "Semibold": "wght600", "Bold": "wght700"}
CATALOG = Path(__file__).resolve().parent.parent / "Sources/Tendril/Resources/Icons.xcassets"

# SF Symbols のテンプレートの座標（100pt の文字、Medium の段）
CAPLINE, BASELINE = 1055.54, 1126.0
SIZE = 116.0  # 960 四方の絵を、この大きさに縮める
SCALE = SIZE / 960


def fetch(name: str, variant: str) -> str:
    with urllib.request.urlopen(URL.format(name=name, variant=variant), timeout=20) as response:
        svg = response.read().decode()
    paths = re.findall(r'<path d="([^"]+)"\s*/>', svg)
    if len(paths) != 1 or 'viewBox="0 -960 960 960"' not in svg or not re.fullmatch(r"[MmLlHhVvCcSsQqTtAaZz0-9eE., +-]+", paths[0]):
        sys.exit(f"想定と違う SVG です: {name}（{variant}）")
    return paths[0]


def template(name: str) -> str:
    guides, symbols = [], []
    y = (CAPLINE + BASELINE) / 2 + 480 * SCALE  # 大文字の高さの中央にそろえる
    for i, (weight, variant) in enumerate(WEIGHTS.items()):
        x = 500 + i * 300
        for side, edge in (("left", x), ("right", x + SIZE)):
            guides.append(f'  <line id="{side}-margin-{weight}-M" style="fill:none;stroke:#00AEEF;stroke-width:0.5;opacity:1.0;" '
                          f'x1="{edge}" x2="{edge}" y1="1030.79" y2="1150.12"/>')
        symbols.append(f'  <g id="{weight}-M" transform="matrix({SCALE:.6f} 0 0 {SCALE:.6f} {x} {y:.4f})">\n'
                       f'   <path d="{fetch(name, variant)}"/>\n  </g>')
    line = '  <line id="{}" style="fill:none;stroke:#27AAE1;stroke-width:0.5;opacity:1.0;" x1="263" x2="3036" y1="{}" y2="{}"/>'
    return "\n".join([
        '<?xml version="1.0" encoding="UTF-8"?>',
        f'<!-- Material Symbols Rounded "{name}" (Google, Apache License 2.0) から変換 -->',
        '<svg version="1.1" xmlns="http://www.w3.org/2000/svg" width="3300" height="2200">',
        ' <g id="Notes">',
        '  <rect height="2200" id="artboard" style="fill:white;opacity:1" width="3300" x="0" y="0"/>',
        '  <text id="template-version" style="stroke:none;fill:black;font-family:sans-serif;font-size:13;text-anchor:end;" '
        'transform="matrix(1 0 0 1 3036 1933)">Template v.3.0</text>',
        ' </g>',
        ' <g id="Guides">',
        # 絵は Medium だけでよいが、基準線は 3 段とも必要（段の間隔は 430）
        *(line.format(f"{kind}-{size}", y + shift, y + shift) for size, shift in (("S", -430), ("M", 0), ("L", 430))
          for kind, y in (("Capline", CAPLINE), ("Baseline", BASELINE))), *guides,
        ' </g>',
        ' <g id="Symbols">', *symbols, ' </g>', '</svg>', ''])


def main() -> None:
    if len(sys.argv) != 3 or not re.fullmatch(r"[a-z0-9_]+", sys.argv[1]) or not re.fullmatch(r"[a-z0-9]+(\.[a-z0-9]+)*", sys.argv[2]):
        sys.exit(__doc__)
    source, name = sys.argv[1:]
    svg = template(source)
    info = {"author": "xcode", "version": 1}
    folder = CATALOG / f"{name}.symbolset"
    folder.mkdir(parents=True, exist_ok=True)
    (CATALOG / "Contents.json").write_text(json.dumps({"info": info}, indent=2) + "\n")
    (folder / "Contents.json").write_text(
        json.dumps({"info": info, "symbols": [{"filename": f"{name}.svg", "idiom": "universal"}]}, indent=2) + "\n")
    (folder / f"{name}.svg").write_text(svg, encoding="utf-8")
    print(f"{source} → {folder.relative_to(CATALOG.parents[3])}")


main()
