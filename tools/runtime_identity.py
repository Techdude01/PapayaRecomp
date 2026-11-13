"""Record verified package inputs before codesign rewrites the app's signature envelope."""
from __future__ import annotations

import hashlib
import json
from pathlib import Path
import sys


def sha256(path: Path) -> str:
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def package_identity(build: Path, macos: Path, entitlements: Path, recipe: Path) -> dict:
    """Verify copied bytes before signing; fail if packaging mixed different build files."""
    sources = {"cosmicR": build / "cosmic_destruct", "librexruntime.dylib": build / "librexruntime.dylib",
               "librexgpu-xenos.dylib": build / "librexgpu-xenos.dylib",
               "libvulkan.1.dylib": build / "vulkan/lib/libvulkan.1.dylib"}
    hashes = {}
    for name, source in sources.items():
        copied = sha256(macos / name)
        if copied != sha256(source):
            raise ValueError(f"packaged {name} does not match its build input; rebuild/package again")
        hashes[name] = copied
    return {"schema": 1, "binary_inputs": hashes,
            "packaging_inputs": {"entitlements": sha256(entitlements),
                                 "Info.plist": sha256(macos.parent / "Info.plist"),
                                 "package-app": sha256(recipe)}}


if __name__ == "__main__":
    build, macos, entitlements, recipe, output = map(Path, sys.argv[1:])
    output.write_text(json.dumps(package_identity(build, macos, entitlements, recipe), indent=2) + "\n")
