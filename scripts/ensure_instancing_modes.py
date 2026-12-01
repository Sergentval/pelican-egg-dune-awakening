#!/usr/bin/env python3
"""Force the Director's instancing mode for maps mock-k8s starts on demand.

mock-k8s starts an on-demand map when the Director logs

  Received travel request for N player(s) to <MAP> (instancingMode=ClassicalInstancing)

(see mock-k8s/internal/traveldemand). The Director logs that mode from the
``[ InstancingModes ]`` section of its config. Its built-in
director_config.ini (game 1.6.0.0) says ``PolarCap_1=Dimension``, so a travel
request to the Polar Cap is logged with ``instancingMode=Dimension``: nothing
starts the instance and the player waits "In Queue … Server Status: OFFLINE"
forever. Funcom's own scripts/setup/update_maps.sh sets
``PolarCap_1=ClassicalInstancing`` for the same map on k3s battlegroups.

This rewrites the runtime copies of the config (never the operator's file
under server/state/) so every map in FORCED has the mode mock-k8s needs:
an existing line for the map in the section is replaced, a missing one is
added, and a missing section is appended. Everything else stays
byte-identical. Idempotent.

Usage: ensure_instancing_modes.py <director.ini> [<director.ini> ...]
Exit codes: 0 done, 2 usage, 1 a file could not be read or written.
"""
from __future__ import annotations

import re
import sys
from pathlib import Path

FORCED: dict[str, str] = {
    "PolarCap_1": "ClassicalInstancing",
}

_SECTION = re.compile(r"^\s*\[\s*([^\]]*?)\s*\]\s*$")
_KEY = re.compile(r"^\s*([A-Za-z0-9_]+)\s*=")


def ensure(text: str, forced: dict[str, str] = FORCED) -> tuple[str, list[str]]:
    """Return (new text, maps whose line was added or changed)."""
    lines = text.splitlines(keepends=True)
    if lines and not lines[-1].endswith("\n"):
        lines[-1] += "\n"

    start = next((i for i, ln in enumerate(lines)
                  if (m := _SECTION.match(ln)) and m.group(1) == "InstancingModes"), None)
    changed: list[str] = []
    if start is None:
        if lines and lines[-1].strip():
            lines.append("\n")
        lines.append("[ InstancingModes ]\n")
        lines += [f"{name}={mode}\n" for name, mode in forced.items()]
        return "".join(lines), list(forced)

    end = next((i for i in range(start + 1, len(lines)) if _SECTION.match(lines[i])), len(lines))
    seen: set[str] = set()
    for i in range(start + 1, end):
        m = _KEY.match(lines[i])
        if not m or m.group(1) not in forced:
            continue
        name = m.group(1)
        wanted = f"{name}={forced[name]}\n"
        seen.add(name)
        if lines[i].strip() != wanted.strip():
            lines[i] = wanted
            changed.append(name)

    missing = [n for n in forced if n not in seen]
    lines[start + 1:start + 1] = [f"{n}={forced[n]}\n" for n in missing]
    changed += missing
    return "".join(lines), changed


def main(argv: list[str]) -> int:
    if len(argv) < 2:
        sys.stderr.write("usage: ensure_instancing_modes.py <director.ini> [...]\n")
        return 2
    status = 0
    for arg in argv[1:]:
        path = Path(arg)
        try:
            text = path.read_text(encoding="utf-8")
            new, changed = ensure(text)
            if changed:
                path.write_text(new, encoding="utf-8")
                print(f"instancing modes: {path.name}: set {', '.join(f'{n}={FORCED[n]}' for n in changed)}")
        except (OSError, UnicodeDecodeError) as exc:
            sys.stderr.write(f"ensure_instancing_modes: {path}: {exc}\n")
            status = 1
    return status


if __name__ == "__main__":
    sys.exit(main(sys.argv))
