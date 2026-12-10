"""Write unconditional class grants through the requested level from build 16042."""
import argparse
import struct
from pathlib import Path


def grants(path, through):
    data = path.read_bytes()
    if len(data) < 96 or data[:4] != b"LBTD":
        raise ValueError("Invalid table header")
    stride, columns, _, count, _, offset = struct.unpack_from("<6Q", data, 24)
    if (stride, columns) != (24, 6) or 96 + offset + count * stride > len(data):
        raise ValueError("Invalid SpellLevel layout")
    rows = data[96 + offset:96 + offset + count * stride]
    for _, cls, level, prerequisite, spell, _ in struct.iter_unpack("<5If", rows):
        if cls in (1, 2, 3, 4, 5, 7) and 1 <= level <= through and not prerequisite:
            yield cls, level, spell


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("table", type=Path)
    parser.add_argument("--through", type=int, required=True)
    args = parser.parse_args()
    print("class,level,spell")
    for grant in sorted(grants(args.table, args.through)):
        print(*grant, sep=",")
