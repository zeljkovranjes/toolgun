#!/usr/bin/env python3
"""Files with very much in them, for the pictures of the windows:
  big_data.py CHARACTER.glb OUT
clips_0, clips_1, clips_50 and clips_2000.glb (the character with that many
clips), bones_500.glb, surfaces_300/ (materials) and findings_1000/ (a project
with that many unused files). A few names are long, without spaces, Cyrillic or
Chinese."""
import json, os, struct, sys, zlib

LONG = ["a_very_long_name_that_goes_on_and_on_" * 3 + "until_it_is_120",
        "Averylongnamewithoutanyspaceorunderscoreinit" * 3,
        "ходьба вперёд с тяжёлым ящиком в обеих руках " * 2,
        "向前走并拿着一个很重的箱子然后把它放在地上" * 3]
DOES = ["Walk", "Run", "Idle", "Jump", "Crouch", "Reload", "Attack", "Death", "Wave", "Climb"]


def name(i):
    if i % 500 in (3, 4, 5, 6):
        return LONG[i % 500 - 3][:120]
    return "%s_%s_%04d" % (DOES[i % len(DOES)], "NESW"[i // len(DOES) % 4], i)


def read_glb(path):
    data = open(path, "rb").read()
    size = struct.unpack_from("<I", data, 12)[0]
    rest = 20 + size
    return json.loads(data[20:rest]), data[rest + 8:]


def write_glb(path, doc, binary):
    text = json.dumps(doc).encode()
    text += b" " * (-len(text) % 4)
    binary += b"\0" * (-len(binary) % 4)
    with open(path, "wb") as f:
        f.write(struct.pack("<4sII", b"glTF", 2, 28 + len(text) + len(binary)))
        f.write(struct.pack("<I4s", len(text), b"JSON") + text)
        f.write(struct.pack("<I4s", len(binary), b"BIN\0") + binary)


def png(path, color):
    rows = b"".join(b"\0" + bytes(color) * 8 for _ in range(8))
    def chunk(kind, body):
        return struct.pack(">I", len(body)) + kind + body + struct.pack(">I", zlib.crc32(kind + body))
    with open(path, "wb") as f:
        f.write(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 8, 8, 8, 2, 0, 0, 0)) + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b""))


def chain(path, count):
    points, joints, weights, indices, binds, nodes = [], [], [], [], [], []
    for i in range(count):
        nodes.append({"name": "bone_%03d" % i if i % 100 != 3 else LONG[i // 100 % 4][:120], "translation": [0, 0.01 if i else 0, 0]})
        if i:
            nodes[i - 1]["children"] = [i]
        y = 0.01 * i
        binds.append([1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, -y, 0, 1])
        first = len(points)
        points += [(-0.05, y, 0), (0.05, y, 0), (0, y + 0.01, 0.05)]
        joints += [(i, 0, 0, 0)] * 3
        weights += [(1, 0, 0, 0)] * 3
        indices += [first, first + 1, first + 2]
    views, blob = [], b""
    for body in (b"".join(struct.pack("<3f", *p) for p in points), b"".join(struct.pack("<4H", *j) for j in joints),
                 b"".join(struct.pack("<4f", *w) for w in weights), struct.pack("<%dH" % len(indices), *indices),
                 b"".join(struct.pack("<16f", *b) for b in binds)):
        blob += b"\0" * (-len(blob) % 4)
        views.append({"buffer": 0, "byteOffset": len(blob), "byteLength": len(body)})
        blob += body
    n = len(points)
    write_glb(path, {
        "asset": {"version": "2.0"}, "scene": 0, "scenes": [{"nodes": [0, count]}],
        "nodes": nodes + [{"name": "chain", "mesh": 0, "skin": 0}],
        "meshes": [{"primitives": [{"attributes": {"POSITION": 0, "JOINTS_0": 1, "WEIGHTS_0": 2}, "indices": 3}]}],
        "skins": [{"joints": list(range(count)), "inverseBindMatrices": 4}],
        "buffers": [{"byteLength": len(blob)}], "bufferViews": views,
        "accessors": [
            {"bufferView": 0, "componentType": 5126, "count": n, "type": "VEC3", "min": [-0.05, 0, 0], "max": [0.05, 0.01 * count, 0.05]},
            {"bufferView": 1, "componentType": 5123, "count": n, "type": "VEC4"},
            {"bufferView": 2, "componentType": 5126, "count": n, "type": "VEC4"},
            {"bufferView": 3, "componentType": 5123, "count": len(indices), "type": "SCALAR"},
            {"bufferView": 4, "componentType": 5126, "count": count, "type": "MAT4"}]}, blob)


def main():
    character, out = sys.argv[1:3]
    os.makedirs(out, exist_ok=True)
    doc, binary = read_glb(character)
    # Short ones: it is the number that counts.
    frames = lambda clip: doc["accessors"][doc["animations"][clip]["samplers"][0]["input"]]["count"]
    clips = [doc["animations"][i] for i in sorted(range(len(doc["animations"])), key=frames)[:3]]
    for count in (0, 1, 50, 2000):
        # Of very many only what a few bones do, or the file is a gigabyte once read.
        few = lambda clip: dict(clip, channels=clip["channels"][:6], samplers=clip["samplers"][:max(c["sampler"] for c in clip["channels"][:6]) + 1])
        doc["animations"] = [dict(few(clips[i % len(clips)]) if count > 50 else clips[i % len(clips)], name=name(i)) for i in range(count)]
        if not count:
            del doc["animations"]
        write_glb("%s/clips_%d.glb" % (out, count), doc, binary)
    chain(out + "/bones_500.glb", 500)
    os.makedirs(out + "/surfaces_300", exist_ok=True)
    for i in range(300):
        stem = ("wood wall brick floor metal grass cloth stone".split()[i % 8] + "_%03d" % i) if i % 60 != 3 else LONG[i // 60 % 4][:100].replace(" ", "_")
        png("%s/surfaces_300/%s_color.png" % (out, stem), (i % 256, 90, 140))
    project = out + "/findings_1000"
    os.makedirs(project + "/Assets/textures", exist_ok=True)
    with open(project + "/big.sbproj", "w") as f:
        json.dump({"Title": "Big", "Type": "game", "Org": "local", "Ident": "big", "Schema": 1, "PackageReferences": []}, f)
    for i in range(1000):
        png("%s/Assets/textures/%s.png" % (project, name(i).replace(" ", "_")), (i % 256, i // 256, 77))


main()
