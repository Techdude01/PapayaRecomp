#!/usr/bin/env python3
"""Keep non-volatile VMX registers (v14..v31, v64..v127) in ctx.

ReXGlue's non_volatile_as_local = true localizes r14..r31, f14..f31, and
v14..v31/v64..v127 and elides __savevmx_*/__restvmx_* millicode calls.
Xbox 360 WMV9/XMV decoder routines share non-volatile VMX registers across
non-ABI helper and tail-call boundaries without __savevmx/__restvmx, so keeping
VMX registers in ctx while preserving local GPR/FPR variables fixes FMV macroblock
corruption without crashing or sacrificing the CPU speedup.
"""

from __future__ import annotations

import pathlib
import re
import sys

INIT_MILLI_RE = re.compile(r"\{\s*0x([0-9A-Fa-f]+),\s*(__(?:save|rest)vmx_\d+)\s*\}")
FUNC_START_RE = re.compile(r"^DEFINE_REX_FUNC\(([^)]+)\) \{")
BRANCH_COMMENT_RE = re.compile(r"^\t// (bl|b) 0x([0-9A-Fa-f]+)\s*$")
MILLI_CALL_RE = re.compile(r"^\t__(?:save|rest)vmx_\d+\(ctx, base\);$")
VREG_DECL_RE = re.compile(
    r"^\tPPCVRegister v(?:1[4-9]|2[0-9]|3[01]|6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\{\};$"
)
VREG_SYNC_RE = re.compile(
    r"^\t(?:ctx\.(v(?:1[4-9]|2[0-9]|3[01]|6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])) = \1|\1 = ctx\.\1);$"
)
VREG_USE_RE = re.compile(
    r"(?<![.\w])(v(?:1[4-9]|2[0-9]|3[01]|6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7]))\b"
)
INCLUDE_FUNCS_RE = re.compile(r'^#include "[^"]*_funcs(?:\.\d+)?\.h"\s*$')


def load_vmx_millicode(gen_dir: pathlib.Path) -> dict[int, str]:
    init_files = sorted(gen_dir.glob("*_init.cpp"))
    if not init_files:
        raise RuntimeError(f"No *_init.cpp found in {gen_dir}")
    mapping: dict[int, str] = {}
    for init_path in init_files:
        text = init_path.read_text()
        for addr_hex, name in INIT_MILLI_RE.findall(text):
            mapping[int(addr_hex, 16)] = name
    return mapping


def process_file(path: pathlib.Path, vmx_milli: dict[int, str]) -> tuple[bool, int]:
    cur_text = path.read_text()
    lines = cur_text.splitlines(keepends=True)

    out_lines: list[str] = []
    needed_decls: set[str] = set()
    in_fn = False
    pending_bl_milli: str | None = None
    pending_b_milli: str | None = None
    restored = 0

    for idx, raw_line in enumerate(lines):
        line = raw_line
        stripped = line.rstrip("\r\n")

        if FUNC_START_RE.match(stripped):
            in_fn = True
            pending_bl_milli = None
            pending_b_milli = None
            out_lines.append(line)
            continue

        if in_fn and line.startswith("}"):
            in_fn = False
            pending_bl_milli = None
            pending_b_milli = None
            out_lines.append(line)
            continue

        if not in_fn:
            out_lines.append(line)
            continue

        if pending_b_milli is not None:
            milli = pending_b_milli
            pending_b_milli = None
            if not MILLI_CALL_RE.match(stripped):
                out_lines.append(f"\t{milli}(ctx, base);\n")
                restored += 1

        if VREG_DECL_RE.match(stripped) or VREG_SYNC_RE.match(stripped):
            continue

        if not line.lstrip().startswith("//"):
            line = VREG_USE_RE.sub(r"ctx.\1", line)

        out_lines.append(line)

        if pending_bl_milli is not None and stripped.startswith("\tctx.lr = "):
            milli = pending_bl_milli
            pending_bl_milli = None
            next_stripped = lines[idx + 1].rstrip("\r\n") if idx + 1 < len(lines) else ""
            if not MILLI_CALL_RE.match(next_stripped):
                out_lines.append(f"\t{milli}(ctx, base);\n")
                restored += 1
            continue

        bm = BRANCH_COMMENT_RE.match(stripped)
        if bm:
            kind, addr_hex = bm.group(1), bm.group(2)
            milli = vmx_milli.get(int(addr_hex, 16))
            if milli is not None:
                needed_decls.add(milli)
                if kind == "bl":
                    pending_bl_milli = milli
                else:
                    pending_b_milli = milli

    if needed_decls:
        decl_lines = [
            f"DECLARE_REX_FUNC({name});\n"
            for name in sorted(needed_decls)
            if f"DECLARE_REX_FUNC({name});" not in cur_text
        ]
        if decl_lines:
            inserted = False
            with_decls: list[str] = []
            for l in out_lines:
                with_decls.append(l)
                if not inserted and INCLUDE_FUNCS_RE.match(l.rstrip("\r\n")):
                    with_decls.extend(decl_lines)
                    inserted = True
            out_lines = with_decls

    new_text = "".join(out_lines)
    if new_text != cur_text:
        path.write_text(new_text)
        return True, restored
    return False, restored


def main() -> None:
    if len(sys.argv) != 2:
        print("Usage: postprocess_recomp_vmx.py <generated_dir>", file=sys.stderr)
        sys.exit(2)
    gen_dir = pathlib.Path(sys.argv[1])
    vmx_milli = load_vmx_millicode(gen_dir)
    if not vmx_milli:
        raise RuntimeError(f"No __savevmx_*/__restvmx_* entries found in {gen_dir}")

    recomp_files = sorted(gen_dir.glob("*_recomp.*.cpp"))
    modified = 0
    restored_total = 0
    for path in recomp_files:
        changed, restored = process_file(path, vmx_milli)
        if changed:
            modified += 1
        restored_total += restored

    if modified > 0:
        print(
            f"postprocess_recomp_vmx: checked {len(recomp_files)} files, "
            f"modified {modified} files, restored {restored_total} VMX millicode calls"
        )


if __name__ == "__main__":
    main()
