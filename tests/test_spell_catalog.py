import csv
import unittest
from collections import Counter
from pathlib import Path


DATA = Path(__file__).resolve().parents[1] / "data"


class SpellCatalogTest(unittest.TestCase):
    def test_build_16042_class_grants(self):
        with (DATA / "spell_catalog.csv").open() as source:
            catalog = list(csv.DictReader(source))
        self.assertEqual(len(catalog), 288)
        self.assertEqual(len({row["grant"] for row in catalog}), len(catalog))
        classes = {"Warrior", "Engineer", "Esper", "Medic", "Stalker", "Spellslinger"}
        self.assertEqual(Counter(row["class_name"] for row in catalog), dict.fromkeys(classes, 48))
        conditional = Counter()
        for row in catalog:
            self.assertIn(f"{row['tier']}={row['spell']}", row["tier_spells"].split())
            if int(row["prerequisite"]):
                self.assertTrue(row["prerequisite_terms"])
                conditional[row["class_name"], int(row["level"])] += 1
        self.assertEqual(conditional, {(cls, level): count for cls in classes
                                       for level, count in [(16, 3), (50, 18)]})

        def key(row):
            return row["class"], row["level"], row["spell"]

        with (DATA / "ability_grants.csv").open() as source:
            enabled = Counter(key(row) for row in csv.DictReader(source))
        self.assertEqual(enabled, Counter(key(row) for row in catalog if
                                          row["prerequisite"] == "0" and int(row["level"]) <= 10))


if __name__ == "__main__":
    unittest.main()
