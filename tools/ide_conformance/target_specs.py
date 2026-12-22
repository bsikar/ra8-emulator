"""Shared board tuples, target selection, and target-config writers for IDE conformance."""
import json
from pathlib import Path

BOARDS = (
    ("jlink-ra8e1", "fpb-ra8e1", "001083322193", "FPB-RA8E1", "Cortex-M85 r0p2"),
    ("jlink-ra4t1", "fpb-ra4t1", "001088957027", "FPB-RA4T1", "Cortex-M33 r0p4"),
)
SIM_BOARDS = (("sim-jlink-ra8e1",) + BOARDS[0][1:], ("sim-jlink-ra4t1",) + BOARDS[1][1:])
ALLOWED_SERIALS = tuple(row[2] for row in BOARDS)


def select_target(entry):
    t = entry["target"]
    return dict(
        host_id=t["host_id"],
        probe_id=t["probe_id"],
        board_id=t["board_id"],
        generation=entry["generation"],
        disambiguation=t.get("disambiguation", ""),
    )


def write_targets(path: Path, kind: str, host_id: str, boards=BOARDS, **extra):
    rows = [
        dict(
            kind=kind,
            **extra,
            target=dict(
                managed=False,
                host_id=host_id,
                probe_id=pid,
                board_id=bid,
                probe_serial=sn,
                vendor="Renesas",
                model=mdl,
                cores=core,
                transport="jlink-usb",
            ),
        )
        for pid, bid, sn, mdl, core in boards
    ]
    path.write_text(json.dumps(rows, indent=2), encoding="utf8")
