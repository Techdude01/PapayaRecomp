#!/usr/bin/env python3
"""Lightweight save time-travel tool for cosmicR (~/.local/share/cosmic_destruct)."""

import argparse
import hashlib
import json
import os
import shutil
import struct
import subprocess
import sys
import time
from datetime import datetime, timezone
from pathlib import Path

PROFILE_ID = "B13EBABEBABEBABE"
SAVE_TITLE_ID = "445007F7"
SAVE_SLOT_ID = "00000001"
MISSION_KEY_CRC32 = 0x9067F23C
KNOWN_MISSIONS = {
    0x60EFC224: "china",
    0x962CCBE2: "paris",
    0x4E72BB2B: "rome",
    0x9A9E7E47: "rome-day",
    0x2AACE726: "rome-night",
    0x6882E7BC: "rome-day",
    0x543706AC: "rome-night",
    0xCE47CCF0: "tokyo",
    0x75FC7F9C: "tokyo-day",
    0x3F672406: "tokyo-night",
    0xDF9316FF: "tokyo-day",
    0x45D96FF1: "tokyo-night",
    0x426EFD18: "military",
    0x390B57EE: "military",
    0x8BA90707: "military",
    0xBBE5D88B: "rushmore",
    0x7C49C674: "rushmore",
    0xB41B728D: "rushmore",
    0xF1DA6EA3: "rushmore",
    0x2FBE5092: "rushmore",
    0x477AAA59: "area51",
    0xB000F7BF: "area51",
    0x7FFAF59B: "l_pari",
    0x6C866239: "l_romd",
    0x8C538B27: "l_romn",
    0x05D5685C: "l_chin",
    0x07DB14BE: "l_mili",
    0xA0C0376B: "l_rush",
    0x1FB79A63: "l_tokd",
    0xFF62737D: "l_tokn",
    0x2736BA35: "catacombs",
    0xD7378C36: "colosseum",
    0xA36F5285: "great-wall",
    0x14BBA776: "great-wall",
    0x734087AA: "eiffel",
    0x70B78CF1: "tokyo-tower",
}
USER_ROOT = Path.home() / ".local" / "share" / "cosmic_destruct"
LIVE_SAVE = USER_ROOT / PROFILE_ID
HISTORY_ROOT = USER_ROOT / "save-history"
MANIFEST_PATH = HISTORY_ROOT / "manifest.json"
DEFAULT_BIN = Path(__file__).resolve().parent.parent / "out/build/mac-arm64-release/cosmic_destruct"


def dir_digest(path: Path) -> str:
    h = hashlib.sha256()
    if not path.is_dir():
        return ""
    for p in sorted(path.rglob("*")):
        if p.is_file():
            rel = p.relative_to(path).as_posix()
            h.update(rel.encode("utf-8"))
            h.update(b"\0")
            h.update(p.read_bytes())
            h.update(b"\0")
    return h.hexdigest()[:16]


def load_manifest() -> list[dict]:
    if not MANIFEST_PATH.exists():
        return []
    return json.loads(MANIFEST_PATH.read_text(encoding="utf-8"))


def save_manifest(entries: list[dict]) -> None:
    HISTORY_ROOT.mkdir(parents=True, exist_ok=True)
    MANIFEST_PATH.write_text(json.dumps(entries, indent=2) + "\n", encoding="utf-8")


def sanitize_label(label: str) -> str:
    return "".join(c if c.isalnum() or c in "-_" else "-" for c in label).strip("-")


def _find_tlv_payload(data: bytes, target_key: int) -> bytes | None:
    off = 0x28
    while off + 8 <= len(data):
        key, size = struct.unpack(">II", data[off : off + 8])
        if key == 0 and size == 0:
            break
        if size > len(data) - (off + 8):
            break
        if key == target_key:
            return data[off + 8 : off + 8 + size]
        off += 8 + size
    return None


def decode_save_metadata(src: Path) -> dict:
    slot_dir = src / SAVE_TITLE_ID / SAVE_SLOT_ID
    meta: dict = {}
    game_dat = slot_dir / "game.dat" / "game.dat"
    if game_dat.is_file():
        payload = _find_tlv_payload(game_dat.read_bytes(), MISSION_KEY_CRC32)
        if payload and len(payload) == 4:
            mission_hash = struct.unpack(">I", payload)[0]
            meta["mission"] = KNOWN_MISSIONS.get(mission_hash, f"m{mission_hash:08x}")
    miss_dat = slot_dir / "miss.dat" / "miss.dat"
    if miss_dat.is_file():
        payload = _find_tlv_payload(miss_dat.read_bytes(), MISSION_KEY_CRC32)
        if payload and len(payload) >= 4:
            meta["checkpoint"] = struct.unpack(">I", payload[:4])[0]
    return meta


def format_auto_label(meta: dict) -> str:
    parts = ["auto"]
    if meta.get("mission"):
        parts.append(str(meta["mission"]))
    if "checkpoint" in meta:
        parts.append(f"cp{meta['checkpoint']}")
    return "-".join(parts)


def snapshot_from(src: Path, label: str = "", force: bool = False, ts_override: str | None = None) -> dict | None:
    if not src.is_dir():
        raise FileNotFoundError(f"Save directory not found: {src}")
    digest = dir_digest(src)
    meta = decode_save_metadata(src)
    resolved_label = label or format_auto_label(meta)
    entries = load_manifest()
    if not force and entries and entries[-1]["digest"] == digest:
        if resolved_label and not entries[-1].get("label"):
            entries[-1]["label"] = resolved_label
            save_manifest(entries)
        return None
    ts = ts_override or datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    slug = f"{ts}-{sanitize_label(resolved_label)}" if resolved_label else ts
    snap_id = slug
    i = 2
    while (HISTORY_ROOT / snap_id).exists():
        snap_id = f"{slug}-{i}"
        i += 1
    dest = HISTORY_ROOT / snap_id
    shutil.copytree(src, dest)
    entry = {
        "id": snap_id,
        "timestamp": ts,
        "label": resolved_label,
        "digest": digest,
        "source": str(src),
    }
    if "mission" in meta:
        entry["mission"] = meta["mission"]
    if "checkpoint" in meta:
        entry["checkpoint"] = meta["checkpoint"]
    entries.append(entry)
    save_manifest(entries)
    return entry


def resolve_snapshot(ref: str) -> dict:
    entries = load_manifest()
    if not entries:
        raise SystemExit("No snapshots found yet. Run `snapshot` first.")
    if ref == "latest":
        return entries[-1]
    if ref.isdigit():
        idx = int(ref)
        if 0 <= idx < len(entries):
            return entries[idx]
    matches = [e for e in entries if e["id"] == ref or e.get("label") == ref]
    if not matches:
        matches = [e for e in entries if ref in e["id"] or ref in e.get("label", "")]
    if not matches:
        raise SystemExit(f"Snapshot not found: {ref}")
    return matches[-1]


def cmd_list(_args: argparse.Namespace) -> None:
    entries = load_manifest()
    live_digest = dir_digest(LIVE_SAVE)
    if not entries:
        print("No snapshots yet.")
        return
    for i, e in enumerate(entries):
        marker = " *LIVE*" if e["digest"] == live_digest else ""
        label = f" [{e['label']}]" if e.get("label") else ""
        extra = ""
        if e.get("mission") or "checkpoint" in e:
            m = e.get("mission", "?")
            cp = f" cp{e['checkpoint']}" if "checkpoint" in e else ""
            extra = f" ({m}{cp})"
        print(f"[{i}] {e['id']}{label}{extra}  sha={e['digest']}{marker}")


def cmd_snapshot(args: argparse.Namespace) -> None:
    entry = snapshot_from(LIVE_SAVE, label=args.label or "", force=args.force)
    if entry is None:
        print("No changes since latest snapshot (use --force to duplicate).")
    else:
        print(f"Saved snapshot: {entry['id']} (sha={entry['digest']})")


def cmd_import(args: argparse.Namespace) -> None:
    src = Path(args.path).expanduser().resolve()
    entry = snapshot_from(src, label=args.label or src.name, force=True, ts_override=args.timestamp)
    assert entry is not None
    print(f"Imported snapshot: {entry['id']} (sha={entry['digest']})")


def cmd_restore(args: argparse.Namespace) -> None:
    entry = resolve_snapshot(args.ref)
    snap_dir = HISTORY_ROOT / entry["id"]
    if LIVE_SAVE.is_dir():
        backup = snapshot_from(LIVE_SAVE, label="pre-restore")
        if backup:
            print(f"Backed up current live save -> {backup['id']}")
        shutil.rmtree(LIVE_SAVE)
    shutil.copytree(snap_dir, LIVE_SAVE)
    print(f"Restored live save to: {entry['id']} (sha={entry['digest']})")


def cmd_watch(args: argparse.Namespace) -> None:
    print(f"Watching {LIVE_SAVE} every {args.interval}s (Ctrl+C to stop)...")
    last = dir_digest(LIVE_SAVE)
    if last:
        e = snapshot_from(LIVE_SAVE, label="watch-start")
        if e:
            print(f"Initial snapshot: {e['id']} (sha={e['digest']})")
    try:
        while True:
            time.sleep(args.interval)
            cur = dir_digest(LIVE_SAVE)
            if cur and cur != last:
                time.sleep(0.5)  # debounce multi-file game writes
                cur = dir_digest(LIVE_SAVE)
                e = snapshot_from(LIVE_SAVE)
                if e:
                    print(f"[{datetime.now().strftime('%H:%M:%S')}] Auto-snapshot: {e['id']} (sha={e['digest']})")
                last = cur
    except KeyboardInterrupt:
        print("\nStopped watching.")


def cmd_play(args: argparse.Namespace) -> None:
    entry = resolve_snapshot(args.ref)
    snap_dir = HISTORY_ROOT / entry["id"]
    sandbox = HISTORY_ROOT / "sandboxes" / f"{entry['id']}-{int(time.time())}"
    sandbox_profile = sandbox / PROFILE_ID
    sandbox_profile.parent.mkdir(parents=True, exist_ok=True)
    shutil.copytree(snap_dir, sandbox_profile)
    binary = Path(args.binary).expanduser().resolve()
    repo = Path(__file__).resolve().parent.parent
    extra = list(args.extra)
    if extra and extra[0] == "--":
        extra = extra[1:]
    env = os.environ.copy()
    dyld_dirs = [
        binary.parent,
        repo / "external" / "rexglue-sdk" / "out" / "mac-arm64",
        binary.parent / "cosmicR.app" / "Contents" / "MacOS",
    ]
    existing_dyld = env.get("DYLD_LIBRARY_PATH", "")
    parts = [str(p) for p in dyld_dirs if p.is_dir()]
    if existing_dyld:
        parts.append(existing_dyld)
    env["DYLD_LIBRARY_PATH"] = ":".join(parts)
    cmd = [str(binary), f"--user_data_root={sandbox}", *extra]
    print(f"Launching isolated sandbox from [{entry['id']}] (live save untouched):")
    print("  " + " ".join(cmd))
    if args.detach:
        proc = subprocess.Popen(cmd, env=env, start_new_session=True)
        print(f"Started pid={proc.pid} sandbox={sandbox}")
        return
    proc = subprocess.run(cmd, env=env)
    new_digest = dir_digest(sandbox_profile)
    if new_digest and new_digest != entry["digest"]:
        saved = snapshot_from(sandbox_profile, label=f"from-{entry.get('label') or entry['id']}")
        if saved:
            print(f"Captured sandbox progress -> {saved['id']} (sha={saved['digest']})")
    sys.exit(proc.returncode)


def main() -> None:
    p = argparse.ArgumentParser(description="Save time-travel for cosmicR")
    sub = p.add_subparsers(dest="cmd", required=True)

    sub.add_parser("list", help="List all save snapshots").set_defaults(func=cmd_list)

    sp = sub.add_parser("snapshot", help="Snapshot current live save")
    sp.add_argument("--label", default="", help="Optional label")
    sp.add_argument("--force", action="store_true", help="Save even if unchanged")
    sp.set_defaults(func=cmd_snapshot)

    imp = sub.add_parser("import", help="Import an existing save folder into history")
    imp.add_argument("path", help="Path to savedata folder (containing 445007F7/)")
    imp.add_argument("--label", default="", help="Label for imported snapshot")
    imp.add_argument("--timestamp", default=None, help="Optional UTC timestamp prefix")
    imp.set_defaults(func=cmd_import)

    res = sub.add_parser("restore", help="Restore a snapshot to live save (backs up live first)")
    res.add_argument("ref", help="Snapshot index, id, label, or 'latest'")
    res.set_defaults(func=cmd_restore)

    w = sub.add_parser("watch", help="Auto-snapshot whenever the game writes to live save")
    w.add_argument("--interval", type=float, default=2.0, help="Poll interval seconds")
    w.set_defaults(func=cmd_watch)

    pl = sub.add_parser("play", help="Launch cosmic_destruct in an isolated sandbox seeded from a snapshot")
    pl.add_argument("ref", help="Snapshot index, id, label, or 'latest'")
    pl.add_argument("--binary", default=str(DEFAULT_BIN), help="Path to cosmic_destruct binary")
    pl.add_argument("--detach", action="store_true", help="Launch detached and return immediately")
    pl.set_defaults(func=cmd_play)

    args, unknown = p.parse_known_args()
    if args.cmd == "play":
        args.extra = unknown
    elif unknown:
        p.error(f"unrecognized arguments: {' '.join(unknown)}")
    args.func(args)


if __name__ == "__main__":
    main()
