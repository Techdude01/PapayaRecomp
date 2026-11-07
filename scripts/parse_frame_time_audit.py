#!/usr/bin/env python3
"""Offline parser and reporting tool for FPS Frame-Time Audit.

Implements the offline reporting model specified in docs/fps-frame-time-audit-plan.md:
- Aggregates frame-time audit metrics from app logs ([FRAME_AUDIT]) or CSV files.
- Computes mean, median (p50), p95, p99, and max statistics.
- Separates CPU draw recording, fence waits, wall durations, and workload counters.
- Supports matched A/B comparison between control and candidate runs.

Usage:
    python3 parse_frame_time_audit.py --log run.log --start 8000 --end 8400
    python3 parse_frame_time_audit.py --csv frames.csv --start 8000 --end 8400
    python3 parse_frame_time_audit.py --compare --control control.csv --candidate candidate.csv --start 8000 --end 8400
"""

import argparse
import csv
import json
import math
import os
import re
import sys
from typing import Dict, List, Optional, Tuple

FRAME_AUDIT_KEY_REGEX = re.compile(r"([A-Za-z_][A-Za-z_0-9]*)=([^\s]+)")


AUDIT_EXTRA_FIELDS = (
    "shader_translate_ms", "sampler_prep_ms", "texture_request_ms", "dyn_ms",
    "exec_submit_ms", "submit_count", "copy_resolve_ms", "copy_count", "swap_pre_ms",
    "pre_wall_fence_ms", "pre_wall_fence_count", "break_transfer", "break_framebuffer",
    "break_depth", "break_stencil", "break_color", "break_clear", "break_area",
    "break_barrier", "break_force", "break_submission", "occlusion_wait_ms",
    "occlusion_wait_count", "memexport_wait_ms", "memexport_wait_count",
    "timeline_other_ms", "ring_idle_ms", "wait_mem_ms", "wait_reg_ms", "pm4_exclusive_ms",
    "draw_exclusive_ms", "copy_exclusive_ms", "swap_exclusive_ms", "exec_ms", "queue_submit_ms",
    "fence_in_wall_ms", "interrupt_ms", "swap_packet_ms", "coherent_ms", "pending_fns_ms",
    "end_command_buffer_ms", "wait_mem_count", "wait_reg_count", "wait_top_address",
    "wait_top_is_memory", "wait_top_polls", "wait_address_overflow",
    "reset_fence_ms", "queue_acquire_ms", "queue_acquire_count",
    "gpu_submit_ms", "gpu_frame_ms", "gpu_complete_interval_ms",
    "break_barrier_shmem", "break_barrier_texture", "break_barrier_rt",
    "break_barrier_prim", "break_barrier_other",
    "shmem_hoist_fallbacks", "shmem_hoist_successes",
    "break_growth_only", "break_growth_framebuffer", "break_framebuffer_only",
    "retained_depth_only_draws",
    "transfer_guest_scope_reuses",
)
TIMELINE_FIELDS = ("timeline_other_ms", "ring_idle_ms", "wait_mem_ms", "wait_reg_ms",
                   "pm4_exclusive_ms", "draw_exclusive_ms", "copy_exclusive_ms",
                   "swap_exclusive_ms", "exec_ms", "queue_submit_ms", "fence_in_wall_ms")
TIMELINE_OPTIONAL_FIELDS = ("interrupt_ms", "swap_packet_ms", "coherent_ms", "pending_fns_ms",
                            "end_command_buffer_ms", "reset_fence_ms", "queue_acquire_ms")


class FrameRecord:
    __slots__ = AUDIT_EXTRA_FIELDS + (
        "frame",
        "draws",
        "wall_ms",
        "total_draw_ms",
        "prim_ms",
        "rts_ms",
        "pipe_ms",
        "bind_ms",
        "shmem_ms",
        "bar_rp_ms",
        "vk_draw_ms",
        "fence_wait_ms",
        "fence_waits",
        "other_ms",
        "resolve_attempts",
        "resolve_successes",
        "resolve_empty",
        "resolve_bytes",
        "color_clears",
        "depth_clears",
        "passes",
        "swap_interval_ms",
        "main_passes",
        "transfer_passes",
        "main_render_area_pixels",
    )

    def __init__(self, **kwargs):
        for field in AUDIT_EXTRA_FIELDS:
            setattr(self, field, None)
        self.swap_interval_ms = None
        self.main_passes = None
        self.transfer_passes = None
        self.main_render_area_pixels = None
        for k, v in kwargs.items():
            setattr(self, k, v)


def parse_log_file(filepath: str) -> List[FrameRecord]:
    records = []
    with open(filepath, "r", encoding="utf-8", errors="replace") as f:
        for line in f:
            if "[FRAME_AUDIT]" not in line:
                continue
            fields = dict(FRAME_AUDIT_KEY_REGEX.findall(line.split("[FRAME_AUDIT]", 1)[1]))
            required = ("frame", "draws", "wall_ms", "total_draw_ms", "prim_ms", "rts_ms",
                        "pipe_ms", "bind_ms", "shmem_ms", "bar_rp_ms", "vk_draw_ms",
                        "fence_wait_ms", "fence_waits", "other_ms", "resolves", "res_bytes",
                        "color_clears", "depth_clears", "passes")
            if not all(name in fields for name in required):
                continue
            resolve_counts = fields["resolves"].split("/")
            if len(resolve_counts) != 3:
                continue
            records.append(FrameRecord(
                frame=int(fields["frame"]), draws=int(fields["draws"]),
                wall_ms=float(fields["wall_ms"]), total_draw_ms=float(fields["total_draw_ms"]),
                prim_ms=float(fields["prim_ms"]), rts_ms=float(fields["rts_ms"]),
                pipe_ms=float(fields["pipe_ms"]), bind_ms=float(fields["bind_ms"]),
                shmem_ms=float(fields["shmem_ms"]), bar_rp_ms=float(fields["bar_rp_ms"]),
                vk_draw_ms=float(fields["vk_draw_ms"]), fence_wait_ms=float(fields["fence_wait_ms"]),
                fence_waits=int(fields["fence_waits"]), other_ms=float(fields["other_ms"]),
                resolve_attempts=int(resolve_counts[0]), resolve_successes=int(resolve_counts[1]),
                resolve_empty=int(resolve_counts[2]), resolve_bytes=int(fields["res_bytes"]),
                color_clears=int(fields["color_clears"]), depth_clears=int(fields["depth_clears"]),
                passes=int(fields["passes"]),
                **{name: float(fields[name]) if name in fields else None
                   for name in AUDIT_EXTRA_FIELDS},
            ))
    return records


def parse_csv_file(filepath: str) -> List[FrameRecord]:
    records = []
    with open(filepath, "r", encoding="utf-8", errors="replace") as f:
        reader = csv.DictReader(f)
        for row in reader:
            records.append(
                FrameRecord(
                    **{field: float(row[field]) if row.get(field) else None
                       for field in AUDIT_EXTRA_FIELDS},
                    frame=int(row["frame"]),
                    draws=int(row["draws"]),
                    wall_ms=float(row["wall_ms"]),
                    total_draw_ms=float(row["total_draw_ms"]),
                    prim_ms=float(row["prim_ms"]),
                    rts_ms=float(row["rts_ms"]),
                    pipe_ms=float(row["pipe_ms"]),
                    bind_ms=float(row["bind_ms"]),
                    shmem_ms=float(row["shmem_ms"]),
                    bar_rp_ms=float(row["bar_rp_ms"]),
                    vk_draw_ms=float(row["vk_draw_ms"]),
                    fence_wait_ms=float(row["fence_wait_ms"]),
                    fence_waits=int(row["fence_waits"]),
                    other_ms=float(row["other_ms"]),
                    resolve_attempts=int(row["resolve_attempts"]),
                    resolve_successes=int(row["resolve_success"]),
                    resolve_empty=int(row["resolve_empty"]),
                    resolve_bytes=int(row["resolve_bytes"]),
                    color_clears=int(row["color_clears"]),
                    depth_clears=int(row["depth_clears"]),
                    passes=int(row["passes"]),
                    swap_interval_ms=float(row["swap_interval_ms"]) if row.get("swap_interval_ms") else None,
                    main_passes=int(row["main_passes"]) if row.get("main_passes") else None,
                    transfer_passes=int(row["transfer_passes"]) if row.get("transfer_passes") else None,
                    main_render_area_pixels=int(row["main_render_area_pixels"]) if row.get("main_render_area_pixels") else None,
                )
            )
    return records


def percentile(data: List[float], p: float) -> float:
    if not data:
        return 0.0
    sorted_data = sorted(data)
    k = (len(sorted_data) - 1) * p
    f = math.floor(k)
    c = math.ceil(k)
    if f == c:
        return sorted_data[int(k)]
    return sorted_data[int(f)] * (c - k) + sorted_data[int(c)] * (k - f)


class StatsSummary:
    def __init__(self, values: List[float]):
        self.count = len(values)
        if not values:
            self.mean = 0.0
            self.p50 = 0.0
            self.p95 = 0.0
            self.p99 = 0.0
            self.max = 0.0
            self.sum = 0.0
            return
        self.sum = sum(values)
        self.mean = self.sum / len(values)
        self.p50 = percentile(values, 0.50)
        self.p95 = percentile(values, 0.95)
        self.p99 = percentile(values, 0.99)
        self.max = max(values)


def filter_records(
    records: List[FrameRecord], start_frame: Optional[int], end_frame: Optional[int]
) -> List[FrameRecord]:
    filtered = []
    for r in records:
        if start_frame is not None and r.frame < start_frame:
            continue
        if end_frame is not None and r.frame > end_frame:
            continue
        filtered.append(r)
    return filtered


def validate_window(records, start=None, end=None):
    """Reject appended sessions, missing frames and invalid timings before reporting."""
    if not records:
        raise ValueError("No frames in the requested window")
    ids = [r.frame for r in records]
    if len(set(ids)) != len(ids):
        raise ValueError("Duplicate frame IDs: input may contain multiple appended runs")
    lower = min(ids) if start is None else start
    upper = max(ids) if end is None else end
    if set(ids) != set(range(lower, upper + 1)):
        raise ValueError("Missing frame IDs in the requested window")
    for r in records:
        for field in ("wall_ms", "total_draw_ms", "fence_wait_ms"):
            value = getattr(r, field)
            if not math.isfinite(value) or value < 0:
                raise ValueError(f"Invalid {field} at frame {r.frame}")
        if r.swap_interval_ms is not None and (
            not math.isfinite(r.swap_interval_ms) or r.swap_interval_ms <= 0
        ):
            raise ValueError(f"Invalid swap interval at frame {r.frame}")


def observed_swap_stats(records):
    values = [r.swap_interval_ms for r in records]
    return StatsSummary(values) if all(v is not None for v in values) else None


def print_single_report(records: List[FrameRecord], title: str = "Frame-Time Audit Report"):
    if not records:
        print(f"[{title}] No records found.")
        return

    frames = [r.frame for r in records]
    min_frame, max_frame = min(frames), max(frames)
    total_frames = len(records)

    wall_stats = StatsSummary([r.wall_ms for r in records])
    draw_stats = StatsSummary([r.total_draw_ms for r in records])
    fence_stats = StatsSummary([r.fence_wait_ms for r in records])
    draw_count_stats = StatsSummary([float(r.draws) for r in records])

    # Component breakdowns
    prim_stats = StatsSummary([r.prim_ms for r in records])
    rts_stats = StatsSummary([r.rts_ms for r in records])
    pipe_stats = StatsSummary([r.pipe_ms for r in records])
    bind_stats = StatsSummary([r.bind_ms for r in records])
    shmem_stats = StatsSummary([r.shmem_ms for r in records])
    bar_stats = StatsSummary([r.bar_rp_ms for r in records])
    vk_stats = StatsSummary([r.vk_draw_ms for r in records])
    other_stats = StatsSummary([r.other_ms for r in records])

    # Workload totals
    total_resolves = sum(r.resolve_attempts for r in records)
    total_res_ok = sum(r.resolve_successes for r in records)
    total_res_bytes = sum(r.resolve_bytes for r in records)
    total_color_clears = sum(r.color_clears for r in records)
    total_depth_clears = sum(r.depth_clears for r in records)
    total_passes = sum(r.passes for r in records)
    total_fence_waits = sum(r.fence_waits for r in records)

    swaps = observed_swap_stats(records)

    print("=" * 78)
    print(f"  {title}")
    print("=" * 78)
    print(f"Frames Analyzed : {total_frames} (Frames {min_frame} .. {max_frame})")
    if swaps:
        print(f"Guest Swap Rate: {1000.0 / swaps.mean:.2f} swaps/s (entry-to-entry host timing)")
    else:
        print(f"Recorded-frame reciprocal: {1000.0 / wall_stats.mean:.2f}/s (not measured guest swap rate)")
    print(f"Mean Draws/Frame: {draw_count_stats.mean:.1f}")
    print("-" * 78)
    print(f"{'Metric':<25} {'Mean':>10} {'p50':>10} {'p95':>10} {'p99':>10} {'Max':>10}")
    print("-" * 78)
    if swaps:
        print(f"{'Swap Interval (ms)':<25} {swaps.mean:>10.2f} {swaps.p50:>10.2f} {swaps.p95:>10.2f} {swaps.p99:>10.2f} {swaps.max:>10.2f}")
    print(f"{'Wall Duration (ms)':<25} {wall_stats.mean:>10.2f} {wall_stats.p50:>10.2f} {wall_stats.p95:>10.2f} {wall_stats.p99:>10.2f} {wall_stats.max:>10.2f}")
    print(f"{'Total Draw Rec (ms)':<25} {draw_stats.mean:>10.2f} {draw_stats.p50:>10.2f} {draw_stats.p95:>10.2f} {draw_stats.p99:>10.2f} {draw_stats.max:>10.2f}")
    print(f"{'  Primitive Proc':<25} {prim_stats.mean:>10.2f} {prim_stats.p50:>10.2f} {prim_stats.p95:>10.2f} {prim_stats.p99:>10.2f} {prim_stats.max:>10.2f}")
    print(f"{'  Render Target Update':<25} {rts_stats.mean:>10.2f} {rts_stats.p50:>10.2f} {rts_stats.p95:>10.2f} {rts_stats.p99:>10.2f} {rts_stats.max:>10.2f}")
    print(f"{'  Pipeline Config':<25} {pipe_stats.mean:>10.2f} {pipe_stats.p50:>10.2f} {pipe_stats.p95:>10.2f} {pipe_stats.p99:>10.2f} {pipe_stats.max:>10.2f}")
    print(f"{'  Descriptor Binding':<25} {bind_stats.mean:>10.2f} {bind_stats.p50:>10.2f} {bind_stats.p95:>10.2f} {bind_stats.p99:>10.2f} {bind_stats.max:>10.2f}")
    print(f"{'  Shared Mem Residency':<25} {shmem_stats.mean:>10.2f} {shmem_stats.p50:>10.2f} {shmem_stats.p95:>10.2f} {shmem_stats.p99:>10.2f} {shmem_stats.max:>10.2f}")
    print(f"{'  Barriers & RenderPass':<25} {bar_stats.mean:>10.2f} {bar_stats.p50:>10.2f} {bar_stats.p95:>10.2f} {bar_stats.p99:>10.2f} {bar_stats.max:>10.2f}")
    print(f"{'  vkCmdDraw Calls':<25} {vk_stats.mean:>10.2f} {vk_stats.p50:>10.2f} {vk_stats.p95:>10.2f} {vk_stats.p99:>10.2f} {vk_stats.max:>10.2f}")
    print(f"{'  Other Rec Time':<25} {other_stats.mean:>10.2f} {other_stats.p50:>10.2f} {other_stats.p95:>10.2f} {other_stats.p99:>10.2f} {other_stats.max:>10.2f}")
    print(f"{'Fence Waits (ms)':<25} {fence_stats.mean:>10.2f} {fence_stats.p50:>10.2f} {fence_stats.p95:>10.2f} {fence_stats.p99:>10.2f} {fence_stats.max:>10.2f}")
    print("-" * 78)
    for field in AUDIT_EXTRA_FIELDS:
        values = [getattr(r, field) for r in records]
        if all(value is not None for value in values):
            stats = StatsSummary(values)
            print(f"{field:<25} {stats.mean:>10.2f} {stats.p50:>10.2f} {stats.p95:>10.2f} {stats.p99:>10.2f} {stats.max:>10.2f}")
    if all(all(getattr(r, field) is not None for field in TIMELINE_FIELDS) for r in records):
        errors = [abs(sum(getattr(r, field) for field in TIMELINE_FIELDS) +
                      sum(getattr(r, field) or 0 for field in TIMELINE_OPTIONAL_FIELDS) - r.wall_ms)
                  for r in records]
        print(f"Exclusive timeline max wall error: {max(errors):.6f} ms")
        print(f"Exclusive timeline mean other / wall: {100 * sum(r.timeline_other_ms for r in records) / sum(r.wall_ms for r in records):.2f}%")
    print("Inclusive timing spans and break reasons can overlap; do not sum them.")
    print("Workload Summary:")
    print(f"  Fence Wait Events : {total_fence_waits} total ({total_fence_waits / total_frames:.1f}/frame)")
    print(f"  Resolves          : {total_resolves} attempted, {total_res_ok} succeeded ({total_res_bytes / (1024*1024):.2f} MB)")
    print(f"  Clears            : {total_color_clears} color clears, {total_depth_clears} depth clears")
    pass_label = "RT scope starts" if all(r.main_passes is not None for r in records) else "Legacy pass counter"
    print(f"  {pass_label}: {total_passes} total ({total_passes / total_frames:.1f}/frame)")
    if all(r.main_passes is not None for r in records):
        print(f"    Main / transfer : {sum(r.main_passes for r in records) / total_frames:.1f} / "
              f"{sum(r.transfer_passes for r in records) / total_frames:.1f} per frame")
        print(f"    Main area pixels: {sum(r.main_render_area_pixels for r in records) / total_frames:.0f}/frame")
    print("=" * 78)


def print_comparison_report(
    control: List[FrameRecord],
    candidate: List[FrameRecord],
    title: str = "Frame-window A/B comparison",
):
    print("=" * 84)
    print(f"  {title}")
    print("=" * 84)
    if not control or not candidate:
        print("Error: Missing control or candidate data for comparison.")
        return
    validate_window(control)
    validate_window(candidate)
    if {r.frame for r in control} != {r.frame for r in candidate}:
        raise ValueError("Control and candidate frame IDs do not match")

    c_wall = StatsSummary([r.wall_ms for r in control])
    k_wall = StatsSummary([r.wall_ms for r in candidate])

    c_draw = StatsSummary([r.total_draw_ms for r in control])
    k_draw = StatsSummary([r.total_draw_ms for r in candidate])

    c_fence = StatsSummary([r.fence_wait_ms for r in control])
    k_fence = StatsSummary([r.fence_wait_ms for r in candidate])

    c_swap, k_swap = observed_swap_stats(control), observed_swap_stats(candidate)
    observed = c_swap is not None and k_swap is not None
    c_fps = 1000.0 / (c_swap.mean if observed else c_wall.mean)
    k_fps = 1000.0 / (k_swap.mean if observed else k_wall.mean)
    fps_delta = k_fps - c_fps
    fps_pct = (fps_delta / c_fps) * 100.0 if c_fps > 0 else 0.0

    print(f"Control Frames  : {len(control)} ({min(r.frame for r in control)} .. {max(r.frame for r in control)})")
    print(f"Candidate Frames: {len(candidate)} ({min(r.frame for r in candidate)} .. {max(r.frame for r in candidate)})")
    label = "Guest Swap Rate" if observed else "Frame reciprocal (not measured swaps)"
    print(f"{label}: {c_fps:.2f} -> {k_fps:.2f}/s ({fps_delta:+.2f}/s, {fps_pct:+.1f}%)")
    print("-" * 84)
    print(f"{'Metric':<25} {'Control Mean':>13} {'Candidate Mean':>15} {'Delta (ms)':>13} {'Change (%)':>13}")
    print("-" * 84)

    metrics = [
        ("Wall Duration", c_wall.mean, k_wall.mean),
        ("Wall p50", c_wall.p50, k_wall.p50),
        ("Wall p95", c_wall.p95, k_wall.p95),
        ("Wall p99", c_wall.p99, k_wall.p99),
        ("Wall max", c_wall.max, k_wall.max),
        ("Total Draw Rec", c_draw.mean, k_draw.mean),
        ("  Primitive Proc", StatsSummary([r.prim_ms for r in control]).mean, StatsSummary([r.prim_ms for r in candidate]).mean),
        ("  Render Target", StatsSummary([r.rts_ms for r in control]).mean, StatsSummary([r.rts_ms for r in candidate]).mean),
        ("  Pipeline Config", StatsSummary([r.pipe_ms for r in control]).mean, StatsSummary([r.pipe_ms for r in candidate]).mean),
        ("  Descriptor Bind", StatsSummary([r.bind_ms for r in control]).mean, StatsSummary([r.bind_ms for r in candidate]).mean),
        ("  Shared Memory", StatsSummary([r.shmem_ms for r in control]).mean, StatsSummary([r.shmem_ms for r in candidate]).mean),
        ("  Barriers / RP", StatsSummary([r.bar_rp_ms for r in control]).mean, StatsSummary([r.bar_rp_ms for r in candidate]).mean),
        ("  vkCmdDraw", StatsSummary([r.vk_draw_ms for r in control]).mean, StatsSummary([r.vk_draw_ms for r in candidate]).mean),
        ("Fence Waits", c_fence.mean, k_fence.mean),
    ]

    for field in AUDIT_EXTRA_FIELDS:
        if all(getattr(r, field) is not None for r in control + candidate):
            metrics.append((field, StatsSummary([getattr(r, field) for r in control]).mean,
                            StatsSummary([getattr(r, field) for r in candidate]).mean))
    if observed:
        metrics[0:0] = [
            (f"Swap {name}", getattr(c_swap, name), getattr(k_swap, name))
            for name in ("mean", "p50", "p95", "p99", "max")
        ]
    for name, c_val, k_val in metrics:
        delta = k_val - c_val
        pct = (delta / c_val) * 100.0 if c_val > 0 else 0.0
        print(f"{name:<25} {c_val:>13.2f} {k_val:>15.2f} {delta:>+13.2f} {pct:>+12.1f}%")

    if observed:
        print(f"Swap interval mean (ms): {c_swap.mean:.3f} -> {k_swap.mean:.3f}")
    for field in ("draws", "passes", "main_passes", "transfer_passes", "main_render_area_pixels"):
        if all(getattr(r, field) is not None for r in control + candidate):
            c_value = sum(getattr(r, field) for r in control) / len(control)
            k_value = sum(getattr(r, field) for r in candidate) / len(candidate)
            print(f"{field} / frame: {c_value:.2f} -> {k_value:.2f}")
    candidate_by_frame = {r.frame: r for r in candidate}
    workload_mismatches = sum(
        any(getattr(r, field) != getattr(candidate_by_frame[r.frame], field)
            for field in ("draws", "resolve_attempts", "resolve_bytes"))
        for r in control
    )
    if workload_mismatches:
        print(f"WARNING: workload counters differ in {workload_mismatches}/{len(control)} frame IDs; "
              "verify scene equivalence before claiming a gain.")
    print("Matching frame IDs alone does not verify build, route, scale or cache equivalence.")
    print("Draw categories and fence waits may overlap; do not add them to infer GPU time.")

    print("=" * 84)


def validate_receipts(control, candidate):
    """Validate a same-binary option A/B; historical missing metadata stays explicit."""
    for field in ("staged_plugin_sha256", "resolution_scale", "capture_frame",
                  "fps_audit_start", "fps_audit_end", "gates"):
        if field not in control or field not in candidate:
            raise ValueError(f"Missing receipt field: {field}")
        if control[field] != candidate[field]:
            raise ValueError(f"Receipt mismatch: {field}")
    for field in ("input_trace_sha256", "replay_clock"):
        if field not in control or field not in candidate:
            print(f"WARNING: historical receipts lack {field}; verify submission metadata separately.")
        elif control[field] != candidate[field]:
            raise ValueError(f"Receipt mismatch: {field}")


def main():
    parser = argparse.ArgumentParser(description="Parse and report FPS frame-time audit metrics.")
    parser.add_argument("--log", type=str, help="Path to app log file containing [FRAME_AUDIT] lines")
    parser.add_argument("--csv", type=str, help="Path to frame audit CSV file")
    parser.add_argument("--start", type=int, default=None, help="Start frame of evaluation interval")
    parser.add_argument("--end", type=int, default=None, help="End frame of evaluation interval")
    parser.add_argument("--compare", action="store_true", help="Perform matched A/B comparison")
    parser.add_argument("--control", type=str, help="Control log or CSV path for comparison")
    parser.add_argument("--candidate", type=str, help="Candidate log or CSV path for comparison")
    parser.add_argument("--control-receipt", help="Control replay receipt for same-binary option A/B")
    parser.add_argument("--candidate-receipt", help="Candidate replay receipt for same-binary option A/B")

    args = parser.parse_args()

    def load_path(path: str) -> List[FrameRecord]:
        if path.endswith(".csv"):
            return parse_csv_file(path)
        return parse_log_file(path)

    if args.compare:
        if bool(args.control_receipt) != bool(args.candidate_receipt):
            parser.error("supply both comparison receipts")
        if args.control_receipt:
            with open(args.control_receipt) as c, open(args.candidate_receipt) as k:
                validate_receipts(json.load(c), json.load(k))
        if not args.control or not args.candidate:
            print("Error: --compare requires both --control and --candidate arguments.", file=sys.stderr)
            sys.exit(1)
        control_records = filter_records(load_path(args.control), args.start, args.end)
        candidate_records = filter_records(load_path(args.candidate), args.start, args.end)
        validate_window(control_records, args.start, args.end)
        validate_window(candidate_records, args.start, args.end)
        print_comparison_report(control_records, candidate_records)
        return

    records = []
    if args.csv:
        records = parse_csv_file(args.csv)
    elif args.log:
        records = parse_log_file(args.log)
    else:
        # Default try finding recent audit csv
        default_csv = "/private/tmp/cosmic-frame-audit.csv"
        if os.path.exists(default_csv):
            print(f"Using default audit CSV: {default_csv}")
            records = parse_csv_file(default_csv)
        else:
            parser.print_help()
            sys.exit(1)

    filtered = filter_records(records, args.start, args.end)
    validate_window(filtered, args.start, args.end)
    print_single_report(filtered)


if __name__ == "__main__":
    try:
        main()
    except ValueError as error:
        print(f"Invalid audit: {error}", file=sys.stderr)
        sys.exit(2)
