#!/usr/bin/env python3
"""Unit tests for ensure_instancing_modes.py (Polar Cap stuck "In Queue").

Run: python3 scripts/test_ensure_instancing_modes.py
"""
import importlib.util
import pathlib
import re
import sys
import tempfile
import unittest

_HERE = pathlib.Path(__file__).resolve().parent
_spec = importlib.util.spec_from_file_location("ensure_instancing_modes", _HERE / "ensure_instancing_modes.py")
assert _spec is not None and _spec.loader is not None
eim = importlib.util.module_from_spec(_spec)
sys.modules["ensure_instancing_modes"] = eim
_spec.loader.exec_module(eim)

# The egg's own template: the section exists, PolarCap_1 is absent.
EGG = """\
[ Battlegroup ]
AuthorizationPreset = BattlegroupInternal

[ InstancingModes ]
DeepDesert_1=ClassicalInstancing

[ CB_Dungeon_Hephaestus ]
NumExtraServers = 0
"""

# Funcom's built-in director_config.ini (1.6.0.0) excerpt: a fresh install
# seeds server/state/director_config.ini from it, Dimension included.
FUNCOM = """\
[ InstancingModes ]
Overmap=SingleServer
Survival_1=Dimension
DeepDesert_1=Dimension
PolarCap_1=Dimension
CB_Story_DestroyedZanovar=ClassicalInstancing

[ PolarCap_1 ]
PlayerHardCap=40
"""


def section(text: str) -> list[str]:
    out, inside = [], False
    for ln in text.splitlines():
        if re.match(r"^\s*\[", ln):
            inside = ln.strip() == "[ InstancingModes ]"
            continue
        if inside and ln.strip():
            out.append(ln.strip())
    return out


class Ensure(unittest.TestCase):
    def test_adds_missing_map_to_egg_template(self):
        out, changed = eim.ensure(EGG)
        self.assertEqual(changed, ["PolarCap_1"])
        self.assertEqual(section(out), ["PolarCap_1=ClassicalInstancing", "DeepDesert_1=ClassicalInstancing"])
        # Only that line is new.
        self.assertEqual(out.replace("PolarCap_1=ClassicalInstancing\n", "", 1), EGG)

    def test_rewrites_dimension_from_funcom_default(self):
        out, changed = eim.ensure(FUNCOM)
        self.assertEqual(changed, ["PolarCap_1"])
        self.assertIn("PolarCap_1=ClassicalInstancing", section(out))
        self.assertNotIn("PolarCap_1=Dimension", out)
        # Other maps, and the [ PolarCap_1 ] section's own keys, are untouched.
        self.assertIn("Survival_1=Dimension", section(out))
        self.assertIn("[ PolarCap_1 ]\nPlayerHardCap=40\n", out)

    def test_appends_section_when_absent(self):
        out, changed = eim.ensure("[ Battlegroup ]\nAuthorizationPreset = BattlegroupInternal")
        self.assertEqual(changed, ["PolarCap_1"])
        self.assertTrue(out.endswith("\n[ InstancingModes ]\nPolarCap_1=ClassicalInstancing\n"), out)

    def test_accepts_header_without_spaces_and_spaced_key(self):
        out, changed = eim.ensure("[InstancingModes]\nPolarCap_1 = Dimension\n")
        self.assertEqual(changed, ["PolarCap_1"])
        self.assertEqual(out, "[InstancingModes]\nPolarCap_1=ClassicalInstancing\n")

    def test_idempotent(self):
        for text in (EGG, FUNCOM, ""):
            once, _ = eim.ensure(text)
            twice, changed = eim.ensure(once)
            self.assertEqual(twice, once)
            self.assertEqual(changed, [])

    def test_mode_matches_what_mock_k8s_starts(self):
        # mock-k8s's travel watcher only starts maps logged with this mode.
        watcher = (_HERE.parent / "mock-k8s/internal/traveldemand/watcher.go").read_text()
        for mode in eim.FORCED.values():
            self.assertIn(f"instancingMode={mode}", watcher)


class Main(unittest.TestCase):
    def test_rewrites_files_in_place(self):
        with tempfile.TemporaryDirectory() as d:
            a, b = pathlib.Path(d, "director.ini"), pathlib.Path(d, "director_config.ini")
            a.write_text(EGG)
            b.write_text(FUNCOM)
            self.assertEqual(eim.main(["x", str(a), str(b)]), 0)
            self.assertIn("PolarCap_1=ClassicalInstancing", section(a.read_text()))
            self.assertIn("PolarCap_1=ClassicalInstancing", section(b.read_text()))

    def test_missing_file_fails_without_stopping_others(self):
        with tempfile.TemporaryDirectory() as d:
            ok = pathlib.Path(d, "director.ini")
            ok.write_text(EGG)
            self.assertEqual(eim.main(["x", str(pathlib.Path(d, "nope.ini")), str(ok)]), 1)
            self.assertIn("PolarCap_1=ClassicalInstancing", ok.read_text())


if __name__ == "__main__":
    unittest.main()
