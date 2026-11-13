#!/usr/bin/env python3
"""Resolve the exact local KosmicKrisp artifact; never substitute an older build."""
from pathlib import Path
import hashlib
import json
import sys

ROOT = Path(__file__).resolve().parent.parent


def resolve_pin(root: Path = ROOT) -> Path:
    pin = json.loads((root / "tools/kosmickrisp-pin.json").read_text())
    artifact = (root / pin["artifact"]).resolve()
    if not artifact.is_relative_to(root.resolve()):
        raise ValueError("pinned driver must be inside the project")
    if not artifact.is_file():
        raise ValueError(f"pinned KosmicKrisp artifact missing: {pin['artifact']}; restore the recorded artifact, do not substitute an older driver")
    actual = hashlib.sha256(artifact.read_bytes()).hexdigest()
    if actual != pin["sha256"]:
        raise ValueError(f"pinned KosmicKrisp hash mismatch: {actual}; expected {pin['sha256']}")
    return artifact


if __name__ == "__main__":
    try:
        print(resolve_pin())
    except (OSError, ValueError, KeyError) as error:
        sys.exit(f"driver pin: {error}")
