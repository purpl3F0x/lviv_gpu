"""A checkerboard floor to the horizon under a black sky, to show what mip levels do: one .glb with
its texture (a PNG), a camera above the floor's center and a light straight down.

The floor is a disc of rings around the point under the camera, each a step further away: lviv_gl
picks one mip level for a whole triangle, so each ring gets its own. gl_test turns it about that
point. The texture holds the whole board, not one tile repeated: the GPU's texture coordinates
reach 16 either way.

Usage: python gltf_checker.py OUT.glb [--height N] [--pitch DEG] [--fov DEG]
"""

import argparse
import json
import math
import struct
import zlib

SIZE = 1024  # the texture, texels across
TEXELS = 4  # a square, texels across: gray three levels down
RADIUS = 3072.0  # the floor's, squares (12 of the texture's 16)
SECTORS = 128
STEP = 1.05  # a ring's outer radius over its inner


def png(size, texels):
    """The board, 8-bit gray"""

    def chunk(kind, data):
        body = kind + data
        return struct.pack(">I", len(data)) + body + struct.pack(">I", zlib.crc32(body))

    period = 2 * texels
    rows = [
        bytes(255 * ((x // texels + y // texels) & 1) for x in range(size)) for y in range(period)
    ]
    raw = b"".join(b"\0" + rows[y % period] for y in range(size))
    return (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", struct.pack(">IIBBBBB", size, size, 8, 0, 0, 0, 0))
        + chunk(b"IDAT", zlib.compress(raw, 9))
        + chunk(b"IEND", b"")
    )


def floor(first):
    """Rings from the radius first to RADIUS and the fan inside them; front faces up"""
    radii = [first]
    while radii[-1] < RADIUS:
        radii.append(min(radii[-1] * STEP, RADIUS))
    positions = [(0.0, 0.0, 0.0)]
    for r in radii:
        for s in range(SECTORS):
            a = 2 * math.pi * s / SECTORS
            positions.append((r * math.cos(a), 0.0, r * math.sin(a)))
    indices = []
    for s in range(SECTORS):
        t = (s + 1) % SECTORS
        indices += [0, 1 + t, 1 + s]
        for k in range(len(radii) - 1):
            a, b = 1 + k * SECTORS, 1 + (k + 1) * SECTORS
            indices += [a + s, a + t, b + t, a + s, b + t, b + s]
    period = SIZE / TEXELS
    texcoords = [(x / period, z / period) for x, _, z in positions]
    return positions, texcoords, indices


def sky(top):
    """A wall round the floor's edge, facing in"""
    positions, indices = [], []
    for s in range(SECTORS):
        a = 2 * math.pi * s / SECTORS
        x, z = RADIUS * math.cos(a), RADIUS * math.sin(a)
        positions += [(x, 0.0, z), (x, top, z)]
        t = (s + 1) % SECTORS
        indices += [2 * s, 2 * t, 2 * t + 1, 2 * s, 2 * t + 1, 2 * s + 1]
    normals = [(-x / RADIUS, 0.0, -z / RADIUS) for x, _, z in positions]
    return positions, normals, indices


def main():
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter
    )
    parser.add_argument("output", help=".glb")
    parser.add_argument("--height", type=float, default=12.0, help="the camera's, squares (12)")
    parser.add_argument("--pitch", type=float, default=38.0, help="degrees down (38)")
    parser.add_argument("--fov", type=float, default=90.0, help="degrees, top to bottom (90)")
    args = parser.parse_args()

    views, accessors, data = [], [], bytearray()

    def view(blob, target=None):
        data.extend(b"\0" * (-len(data) % 4))
        views.append({"buffer": 0, "byteOffset": len(data), "byteLength": len(blob)})
        if target:
            views[-1]["target"] = target
        data.extend(blob)
        return len(views) - 1

    def vectors(rows, kind, bounds=False):
        flat = [c for row in rows for c in row]
        accessors.append(
            {
                "bufferView": view(struct.pack(f"<{len(flat)}f", *flat), 34962),
                "componentType": 5126,
                "count": len(rows),
                "type": kind,
            }
        )
        if bounds:
            accessors[-1]["min"] = [min(c) for c in zip(*rows)]
            accessors[-1]["max"] = [max(c) for c in zip(*rows)]
        return len(accessors) - 1

    def elements(indices, count):
        wide = count > 65535
        blob = struct.pack(f"<{len(indices)}{'I' if wide else 'H'}", *indices)
        accessors.append(
            {
                "bufferView": view(blob, 34963),
                "componentType": 5125 if wide else 5123,
                "count": len(indices),
                "type": "SCALAR",
            }
        )
        return len(accessors) - 1

    def about_x(degrees):
        half = math.radians(degrees) / 2
        return [math.sin(half), 0.0, 0.0, math.cos(half)]

    floor_p, floor_t, floor_i = floor(args.height / 2)
    above = max(args.fov / 2 - args.pitch, 0.0) + 5.0  # the top of the view, and some
    top = RADIUS * math.tan(math.radians(above)) + args.height
    sky_p, sky_n, sky_i = sky(top)
    floor_mesh = {
        "attributes": {
            "POSITION": vectors(floor_p, "VEC3", True),
            "NORMAL": vectors([(0.0, 1.0, 0.0)] * len(floor_p), "VEC3"),
            "TEXCOORD_0": vectors(floor_t, "VEC2"),
        },
        "indices": elements(floor_i, len(floor_p)),
        "material": 0,
    }
    sky_mesh = {
        "attributes": {"POSITION": vectors(sky_p, "VEC3", True), "NORMAL": vectors(sky_n, "VEC3")},
        "indices": elements(sky_i, len(sky_p)),
        "material": 1,
    }
    image = view(png(SIZE, TEXELS))

    rough = {"metallicFactor": 0.0, "roughnessFactor": 1.0}
    lights = {"lights": [{"type": "directional", "intensity": 1.0}]}
    camera = {
        "yfov": math.radians(args.fov),
        "znear": args.height / 4,
        "zfar": 2 * math.hypot(RADIUS, top),
    }
    doc = {
        "asset": {"version": "2.0", "generator": "lviv_gpu: gltf_checker.py"},
        "extensionsUsed": ["KHR_lights_punctual"],
        "extensions": {"KHR_lights_punctual": lights},
        "scene": 0,
        "scenes": [{"nodes": [0, 1, 2, 3]}],
        "nodes": [
            {"name": "floor", "mesh": 0},
            {"name": "sky", "mesh": 1},
            {
                "name": "camera",
                "camera": 0,
                "translation": [0.0, args.height, 0.0],
                "rotation": about_x(-args.pitch),
            },
            {
                "name": "light",
                "rotation": about_x(-90.0),
                "extensions": {"KHR_lights_punctual": {"light": 0}},
            },
        ],
        "cameras": [{"type": "perspective", "perspective": camera}],
        "meshes": [
            {"name": "floor", "primitives": [floor_mesh]},
            {"name": "sky", "primitives": [sky_mesh]},
        ],
        "materials": [
            {"name": "board", "pbrMetallicRoughness": {"baseColorTexture": {"index": 0}, **rough}},
            {
                "name": "black",
                "pbrMetallicRoughness": {"baseColorFactor": [0.0, 0.0, 0.0, 1.0], **rough},
            },
        ],
        "textures": [{"source": 0, "sampler": 0}],
        "samplers": [{"magFilter": 9728, "minFilter": 9984, "wrapS": 10497, "wrapT": 10497}],
        "images": [{"bufferView": image, "mimeType": "image/png"}],
        "accessors": accessors,
        "bufferViews": views,
        "buffers": [{"byteLength": 0}],
    }
    data.extend(b"\0" * (-len(data) % 4))
    doc["buffers"][0]["byteLength"] = len(data)
    text = json.dumps(doc, separators=(",", ":")).encode()
    text += b" " * (-len(text) % 4)
    with open(args.output, "wb") as f:
        f.write(struct.pack("<4sII", b"glTF", 2, 12 + 8 + len(text) + 8 + len(data)))
        f.write(struct.pack("<II", len(text), 0x4E4F534A) + text)
        f.write(struct.pack("<II", len(data), 0x004E4942) + data)
    print(f"{args.output}: {(len(floor_i) + len(sky_i)) // 3} triangles")


if __name__ == "__main__":
    main()
