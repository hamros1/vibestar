"""Export the build 16042 player class catalog from extracted client tables."""
import argparse
import csv
import struct
import sys
from collections import defaultdict
from pathlib import Path


CLASSES = {1: "Warrior", 2: "Engineer", 3: "Esper", 4: "Medic", 5: "Stalker", 7: "Spellslinger"}


def records(path, fields):
    data = path.read_bytes()
    if data[:4] != b"LBTD":
        raise ValueError(f"Invalid table: {path}")
    stride, count, desc, rows, _, start = struct.unpack_from("<6Q", data, 24)
    desc += 96
    start += 96
    names = (desc + 24 * count + 15) & ~15
    columns = {}
    offset = 0
    for i in range(count):
        length, name, kind = struct.unpack_from("<QQH", data, desc + 24 * i)
        name = data[names + name:names + name + 2 * (length - 1)].decode("utf-16le")
        if kind == 130:
            offset = (offset + 7) & ~7
        columns[name] = offset
        offset += 8 if kind == 130 else 4
    if offset > stride or start + rows * stride > len(data):
        raise ValueError(f"Invalid rows: {path}")
    offsets = [columns[field] for field in fields.split()]
    for pos in range(start, start + rows * stride, stride):
        yield tuple(struct.unpack_from("<I", data, pos + col)[0] for col in offsets)


def localized_names(path):
    data = path.read_bytes()
    if data[:4] != b"XETL":
        raise ValueError("Invalid language file")
    count, index, _, strings = struct.unpack_from("<4Q", data, 64)
    offsets = dict(struct.iter_unpack("<II", data[96 + index:96 + index + count * 8]))

    def name(key):
        start = 96 + strings + 2 * offsets[key]
        end = start
        while end < len(data) and data[end:end + 2] != b"\0\0":
            end += 2
        return data[start:end].decode("utf-16le")
    return name


def catalog(directory, language):
    def read(table, fields):
        return records(directory / (table + ".tbl"), fields)

    names = localized_names(language)
    base_names = dict(read("Spell4Base", "ID localizedTextIdName"))
    spells = {}
    tiers = defaultdict(list)
    triggered = defaultdict(set)
    for spell, base, tier, alternate, *events in read("Spell4", "ID spell4BaseIdBaseSpell tierIndex "
            "spell4IdMechanicAlternateSpell spell4IdCastEvent00 spell4IdCastEvent01 spell4IdCastEvent02 spell4IdCastEvent03"):
        spells[spell] = base, tier, alternate
        tiers[base].append((tier, spell))
        triggered[spell].update(x for x in events if x)
    effects = defaultdict(list)
    for effect, spell, kind, a, b in read("Spell4Effects", "ID spellId effectType dataBits00 dataBits01"):
        effects[spell].append((kind, effect))
        if kind == 26:  # Trigger spell, including periodic triggers
            triggered[spell].update(x for x in (a, b) if x in spells)
        elif kind == 14 and b in spells:  # Proc on a combat event
            triggered[spell].add(b)
    conditions = {}
    fields = " ".join(f"{key}{i}" for i in range(3)
                      for key in ("prerequisiteTypeId", "prerequisiteComparisonId", "objectId", "value"))
    for condition, flags, *terms in read("Prerequisite", "ID flags " + fields):
        predicates = [terms[i:i + 4] for i in range(0, len(terms), 4) if terms[i]]
        conditions[condition] = flags, " ".join("/".join(map(str, term)) for term in predicates)
    for row, cls, level, prereq, spell in sorted(read("SpellLevel",
            "ID classId characterLevel prerequisiteId spell4Id"), key=lambda r: (r[1], r[2], r[4])):
        if cls in CLASSES and 1 <= level <= 50:
            base, tier, alternate = spells[spell]
            flags, terms = conditions[prereq] if prereq else (0, "")
            yield (cls, CLASSES[cls], level, row, prereq, flags, terms, base, spell, names(base_names[base]), tier,
                   " ".join(f"{t}={s}" for t, s in sorted(tiers[base])), alternate,
                   " ".join(map(str, sorted(triggered[spell]))),
                   " ".join(f"{kind}={effect}" for kind, effect in sorted(effects[spell])))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("tables", type=Path)
    parser.add_argument("language", type=Path, help="Extracted en-US.bin")
    args = parser.parse_args()
    writer = csv.writer(sys.stdout, lineterminator="\n")
    writer.writerow("class class_name level grant prerequisite prerequisite_flags prerequisite_terms base spell name tier tier_spells alternate direct_triggers effects".split())
    writer.writerows(catalog(args.tables, args.language))
