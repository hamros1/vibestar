"""Emit a transactional MySQL import for a previous WildStar SQLite character database."""

import argparse
import math
from pathlib import Path
import sqlite3


def literal(value):
    if isinstance(value, str):
        value = value.encode("utf-8")
    if isinstance(value, bytes):
        return "X'" + value.hex() + "'"
    if isinstance(value, int) or isinstance(value, float) and math.isfinite(value):
        return repr(value)
    raise ValueError(f"Unexpected value in the SQLite database: {type(value).__name__}")


def emit_table(db, table, columns):
    for row in db.execute(f"SELECT {columns} FROM {table}"):
        values = ",".join(literal(value) for value in row)
        print(f"INSERT INTO {table} ({columns}) VALUES ({values});")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("database", type=Path)
    args = parser.parse_args()
    with sqlite3.connect(args.database.resolve().as_uri() + "?mode=ro", uri=True) as db:
        db.execute("BEGIN")
        print("START TRANSACTION;")
        for realm, owner in db.execute("SELECT DISTINCT realm,owner FROM characters"):
            print(f"INSERT INTO character_rosters (realm,owner) VALUES ({literal(realm)},{literal(owner)});")
        emit_table(db, "characters",
                   "id,realm,owner,name,name_key,creation_id,race,sex,class,faction,path,look_ids,look_values,bones")
        if db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='character_locations'").fetchone():
            emit_table(db, "character_locations", "character_id,world,zone,x,y,z,yaw")
        print("COMMIT;")


if __name__ == "__main__":
    main()
