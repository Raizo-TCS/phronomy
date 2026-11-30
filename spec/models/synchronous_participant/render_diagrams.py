#!/usr/bin/env python3
"""Render the two role views with deterministic, globally distinct SVG IDs."""

from pathlib import Path
import re
import subprocess


def main():
    root = Path(__file__).resolve().parent
    for stem, prefix in (("participant-owner", "spi-owner-"), ("participant-caller", "spi-caller-")):
        svg = subprocess.check_output(["dot", "-Tsvg", str(root / (stem + ".dot"))], text=True)
        svg = re.sub(r'<\?xml[^>]*>\s*', '', svg)
        svg = re.sub(r'<!DOCTYPE.*?\]>\s*', '', svg, flags=re.S)
        svg = re.sub(r'<!DOCTYPE[^>]*>\s*', '', svg, flags=re.S)
        ids = re.findall(r'\bid="([^"]+)"', svg)
        for identifier in sorted(set(ids), key=len, reverse=True):
            svg = svg.replace('id="' + identifier + '"', 'id="' + prefix + identifier + '"')
            svg = svg.replace('href="#' + identifier + '"', 'href="#' + prefix + identifier + '"')
            svg = svg.replace('url(#' + identifier + ')', 'url(#' + prefix + identifier + ')')
        (root / (stem + ".svg")).write_text(svg)


if __name__ == "__main__":
    main()
