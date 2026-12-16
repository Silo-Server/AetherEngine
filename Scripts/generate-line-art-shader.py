#!/usr/bin/env python3
"""Refresh the eight convolution layers in the tiled Metal shader.

Run python3 -I Scripts/generate-line-art-shader.py <Anime4K checkout>/glsl.
The Swift file owns the kernel interface and the original MIT notice.
"""
import base64
from pathlib import Path
import re
import struct
import sys
import textwrap

OUT = Path(__file__).resolve().parents[1] / "Sources/AetherEngine/Video/Metal/LineArtShaderSource.swift"


def weights(path):
    layers = re.split(r"^//!DESC ", path.read_text(), flags=re.MULTILINE)[1:]
    conv = [layer for layer in layers if "-Conv-" in layer.splitlines()[0]]
    if len(conv) != 4:
        raise ValueError(f"{path}: expected four convolution layers")
    for i, layer in enumerate(conv):
        matrices = re.findall(r"mat4\(([^)]+)\)\s*\*\s*go_(\d)\(([^)]+)\)", layer)
        # The kernel indexes each 3x3 matrix bank as dx * 3 + dy.
        order = [(bank, x, y) for bank in range(1 if i == 0 else 2)
                 for x in (-1, 0, 1) for y in (-1, 0, 1)]
        if [(int(bank), *map(float, offset.split(","))) for _, bank, offset in matrices] != order:
            raise ValueError(f"{path}: unexpected weight order in layer {i}")
        for values, _, _ in matrices:
            yield struct.pack("<16e", *map(float, values.split(",")))
        bias, = re.findall(r"result\s*\+=\s*vec4\(([^)]+)\)", layer)
        yield struct.pack("<4e", *map(float, bias.split(",")))


def main(root):
    paths = [root / "Upscale/Anime4K_Upscale_CNN_x2_S.glsl", root / "Restore/Anime4K_Restore_CNN_S.glsl"]
    data = b"".join(chunk for path in paths for chunk in weights(path))
    if len(data) != 4096:
        raise ValueError("unexpected weight count")
    encoded = base64.b64encode(data).decode("ascii")
    block = "\n".join("        " + line for line in textwrap.wrap(encoded, 180))
    before, rest = OUT.read_text().split('    private static let weightsBase64 = """\n')
    _, after = rest.split('\n        """', 1)
    OUT.write_text(before + '    private static let weightsBase64 = """\n' + block + '\n        """' + after)


if __name__ == "__main__":
    main(Path(sys.argv[1]))
