"""Runner contract tests using synthetic CSV/log fixtures; never launch the game."""
import contextlib
import importlib.machinery
import io
import json
import os
from pathlib import Path
import sys
import subprocess
import tempfile
import types
import unittest
from unittest.mock import patch

TOOL = Path(__file__).resolve().parents[1] / "run-game"
runner = types.ModuleType("run_game")
runner.__file__ = str(TOOL)
importlib.machinery.SourceFileLoader("run_game", str(TOOL)).exec_module(runner)


class RunnerTests(unittest.TestCase):
    def test_accepted_combo_defaults_and_explicit_diagnostic_overrides(self):
        profiles = runner.profiles()
        for flag in ("native_x_renderer_aa_scratch_cache", "native_x_renderer_batch_vertex_requests"):
            self.assertTrue(profiles["play"]["cvars"][flag])
            self.assertFalse(profiles["amazon-next-control-180"]["cvars"][flag])
            for name in ("launcher-no-perf", "startup-pink-400-no-perf"):
                self.assertFalse(profiles[name]["cvars"][flag])
        self.assertFalse(profiles["play"]["cvars"]["native_x_renderer_filter_descriptor_bindings"])

    def test_requested_aa_vertex_combo_changes_only_the_two_approved_switches(self):
        profiles = runner.profiles()
        control = profiles["amazon-next-control-180"]
        combo = profiles["amazon-next-aa-vertex-combo-180"]
        self.assertEqual({k: v for k, v in control.items() if k not in ("description", "cvars")},
                         {k: v for k, v in combo.items() if k not in ("description", "cvars")})
        changes = {k: [control["cvars"].get(k), combo["cvars"].get(k)]
                   for k in control["cvars"].keys() | combo["cvars"].keys()
                   if control["cvars"].get(k) != combo["cvars"].get(k)}
        self.assertEqual(changes, {"native_x_renderer_aa_scratch_cache": [False, True],
                                   "native_x_renderer_batch_vertex_requests": [False, True]})
        self.assertFalse(combo["cvars"]["native_x_renderer_filter_descriptor_bindings"])

    def test_next_cpu_candidates_are_isolated_at_explicit_180_cap(self):
        profiles = runner.profiles()
        control = profiles["amazon-next-control-180"]
        self.assertEqual(control["refresh"], 180)
        self.assertEqual(control["cpu_sample_seconds"], 0)
        self.assertNotIn("native_x_renderer_attribution_dir", control["cvars"])
        for name, flag in (("aa-scratch", "native_x_renderer_aa_scratch_cache"),
                           ("vertex-batch", "native_x_renderer_batch_vertex_requests"),
                           ("descriptor-bind", "native_x_renderer_filter_descriptor_bindings")):
            candidate = profiles[f"amazon-next-{name}-180"]
            delta = {k for k in control["cvars"] if control["cvars"][k] != candidate["cvars"][k]}
            self.assertEqual(delta, {flag})
            self.assertFalse(control["cvars"][flag])
            self.assertTrue(candidate["cvars"][flag])
            for key in ("refresh", "frames", "settle_frames", "scale", "trace", "kind"):
                self.assertEqual(control[key], candidate[key])

    def test_pink_400_uses_existing_offscreen_path_and_no_optional_perf(self):
        p = runner.profiles()["startup-pink-400-no-perf"]
        self.assertEqual(p["frames"], 400)
        self.assertEqual(p["cvars"]["native_x_renderer_startup_capture_frames"], 400)
        self.assertTrue(p["cvars"]["hidden_window"])
        self.assertNotIn("strict_hidden_window", p["cvars"])
        self.assertNotIn("native_x_renderer_attribution_dir", p["cvars"])
        for k, value in runner.profiles()["launcher-no-perf"]["cvars"].items():
            if k not in ("cosmic_launcher", "native_x_renderer_attribution_dir"):
                self.assertEqual(p["cvars"][k], value)
        with patch.dict("os.environ", {"MTL_HUD_ENABLED": "1", "NXR_STOP_FRAME": "2", "SDL_AUDIODRIVER": "dummy"}):
            env = runner.launch_environment(p, Path("/run"), Path("/run/trace"), Path("/game"), runner.BUILD)
        self.assertEqual(env["LAUNCH_MODE"], "process")
        self.assertEqual(env["MTL_HUD_ENABLED"], "0")
        self.assertEqual(env["VISIBLE"], "0")
        self.assertNotIn("SDL_AUDIODRIVER", env)
        self.assertNotIn("NXR_STOP_FRAME", env)

    def test_pink_final_argv_block_deduplicates_and_validates_without_launch(self):
        text = (TOOL.parent / "launch-app").read_text()
        block = 'if [[ "${PINK_CAPTURE:-0}" == "1" ]]; then' + text.split(
            'if [[ "${PINK_CAPTURE:-0}" == "1" ]]; then', 1)[1].split('\nLAUNCHED_PID=""', 1)[0]
        script = 'ROOT=$1; DIAG_DIR=$2; shift 2; ARGS=("$@")\n' + block
        with tempfile.TemporaryDirectory(prefix="pink argv ") as temp:
            directory = Path(temp)
            profile = runner.profiles()[runner.PINK_PROFILE]
            env = runner.launch_environment(profile, directory, directory / "trace", directory / "game", runner.BUILD)
            values = profile["cvars"] | {"gpu_plugin": "xenos", "vulkan_driver": "kosmickrisp",
                                         "native_x_renderer": True,
                                         "native_x_renderer_startup_capture_dir": str(directory)}
            arguments = ["--window_width=111", "--native_x_renderer_async_submission=true"]
            arguments += [f"--{k}={str(v).lower() if isinstance(v, bool) else v}" for k, v in values.items()]
            result = subprocess.run(["/bin/bash", "-c", script, "argv-test", str(runner.ROOT), str(directory),
                                     *arguments], env=os.environ | env, capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            saved = json.loads((directory / "effective-argv.json").read_text())
            keys = [a.split("=", 1)[0] for a in saved["argv"]]
            self.assertEqual(len(keys), len(set(keys)))
            self.assertEqual(saved["effective"]["window_width"], "2560")
            self.assertEqual(saved["effective"]["native_x_renderer_async_submission"], "false")
            with self.assertRaises(ValueError):
                runner.validate_hidden_launch(saved["argv"] + ["--fullscreen=true"], env, directory)

    def test_startup_summary_rejects_missing_image_and_unmatched_swapchain_alias(self):
        with tempfile.TemporaryDirectory() as temp:
            directory = Path(temp)
            diagnostics = directory / "diagnostics"
            diagnostics.mkdir()
            records = []
            for stage in runner.CAPTURE_STAGES:
                record = {"event": "image", "stage": stage, "frame": 0, "host_id": 1,
                          "dimensions": [1, 1], "readback_status": "ok", "filename": stage + ".ppm"}
                if stage == "swapchain":
                    record.update(readback_status="same_image", filename="")
                else:
                    (diagnostics / record["filename"]).write_bytes(b"P6\n1 1\n255\n\x00\x00\x00")
                records.append(record)
            manifest = {"status": "captured", "settings": {"cvars": {"native_x_renderer_startup_capture_frames": 1}}}
            capture = diagnostics / "capture.jsonl"
            capture.write_text("".join(json.dumps(r) + "\n" for r in records))
            self.assertTrue(runner.startup_summary(directory, manifest)["valid_capture"])
            swapchain = next(r for r in records if r["stage"] == "swapchain")
            swapchain["host_id"] = 2
            capture.write_text("".join(json.dumps(r) + "\n" for r in records))
            self.assertFalse(runner.startup_summary(directory, manifest)["valid_capture"])
            swapchain["host_id"] = 1
            capture.write_text("".join(json.dumps(r) + "\n" for r in records))
            (diagnostics / "present.ppm").unlink()
            self.assertFalse(runner.startup_summary(directory, manifest)["valid_capture"])

    def test_launcher_does_not_lock_user_video_preferences_or_run_replay(self):
        profile = runner.profiles()["launcher"]
        self.assertTrue(profile["visible"])
        self.assertFalse(profile["replay"])
        self.assertEqual(profile["timeout_seconds"], 0)
        self.assertTrue(profile["cvars"]["cosmic_launcher"])
        self.assertNotIn("native_x_renderer_antialiasing", profile["cvars"])
        self.assertNotIn("native_x_renderer_present_mode", profile["cvars"])
        with tempfile.TemporaryDirectory() as temp:
            directory = Path(temp)
            env = runner.launch_environment(profile, directory, directory / "trace", directory / "game", runner.BUILD)
            self.assertEqual(env["START_LAUNCHER"], "1")
            self.assertEqual(env["MTL_HUD_ENABLED"], "1")
            self.assertEqual(env["COSMICR_HUD_CONTROL"], "launcher")
        self.assertFalse(runner.profiles()["play"]["cvars"]["cosmic_launcher"])
        self.assertFalse(runner.profiles()["baseline-720p"]["cvars"]["cosmic_launcher"])

    def test_launcher_hud_owner_cannot_leak_into_benchmarks(self):
        with tempfile.TemporaryDirectory() as temp, patch.dict("os.environ", {"COSMICR_HUD_CONTROL": "launcher"}):
            directory = Path(temp)
            env = runner.launch_environment(runner.profiles()["baseline-720p"], directory,
                                            directory / "trace", directory / "game", runner.BUILD)
            self.assertNotIn("COSMICR_HUD_CONTROL", env)

    def test_fsr_audit_requires_real_dispatch_and_full_capture_coverage(self):
        with tempfile.TemporaryDirectory() as temp:
            path, manifest = self.fixture(Path(temp), "A", draws=350)
            manifest["settings"] = runner.profiles()["level-fsr-720to1440"]
            manifest["settings"]["frames"] = 600
            self.assertIn("successful FSR dispatch not confirmed", runner.inspect_capture(path, manifest)["issues"])
            log = path / "logs/current.log"
            base = log.read_text().replace("[NXR_ASYNC_SUBMISSION] enabled=false", "[NXR_ASYNC_SUBMISSION] enabled=true")
            base += ("[NXR_MEMORY_RESERVE] device_local_mb=256\n"
                     "FSR 3.1: AMD's FSR 3.1.3 upscaler, 1280x720 to 2560x1440, LDR\n"
                     "FSR 3.1 dispatch #1: color 1280x720 fmt 1, depth 1280x720 fmt 2, motion 1280x720 fmt 3, output 2560x1440 fmt 1, reset true, flags 0, jitter (0,0), result 0\n")
            good = "renderer: frame 6599: FSR 3.1 Performance applied 600 times in 600 frames\n"
            base += "[NXR_TEMPORAL_HISTORY] frame=6599 provider=FSR 3.1 Performance frames=600 applied=600 resets=0 no_camera=0 rejected_motion=0 view_changed=0 jumps=0\n"
            log.write_text(base + good)
            result = runner.inspect_capture(path, manifest)
            self.assertTrue(result["valid_capture"], result["issues"])
            log.write_text((base + good).replace("resets=0", "resets=600"))
            self.assertFalse(runner.inspect_capture(path, manifest)["valid_capture"])
            log.write_text((base + good).replace("motion 1280x720", "motion 640x360"))
            self.assertIn("successful FSR dispatch not confirmed", runner.inspect_capture(path, manifest)["issues"])
            log.write_text(base + good.replace("applied 600", "applied 599"))
            self.assertIn("one successful FSR application per captured frame not confirmed", runner.inspect_capture(path, manifest)["issues"])
            log.write_text(base + good + "[NXR_TEMPORAL_FAILURE] FSR failed; full-resolution SMAA fallback\n")
            self.assertIn("FSR failure or fallback occurred", runner.inspect_capture(path, manifest)["issues"])

    def test_metal_trace_is_bounded_and_attaches_only_to_receipt_pid(self):
        profile = runner.profiles()["level-metal-1440p"]
        self.assertEqual(profile["kind"], "diagnostic")
        self.assertFalse(profile["visible"])
        self.assertEqual(profile["metal_trace_seconds"], 8)
        self.assertEqual(profile["cvars"]["native_x_renderer_device_local_reserve_mb"], 256)
        self.assertTrue(profile["cvars"]["native_x_renderer_async_submission"])
        with tempfile.TemporaryDirectory() as temp, patch.object(runner.subprocess, "Popen") as popen:
            directory = Path(temp)
            _, record = runner.start_metal_trace(4242, 8, directory)
            command = popen.call_args.args[0]
            self.assertEqual(command[command.index("--attach") + 1], "4242")
            self.assertEqual(command[command.index("--output") + 1], str(directory / "metal.trace"))
            self.assertTrue(record["diagnostic_only"])

    def test_amazon_trace_adds_cpu_profiler_without_enabling_draw_attribution(self):
        profile = runner.profiles()["amazon-metal-cpu-720p"]
        self.assertEqual(profile["scale"], 1)
        self.assertEqual(profile["trace"], "out/run-inputs/amazon/input.trace")
        self.assertEqual(profile["kind"], "diagnostic")
        self.assertEqual(profile["cvars"]["native_x_renderer_attribution_dir"], "")
        # scale is already emitted by launch-app; CLI11 rejects a second numeric option.
        for name in ("amazon-metal-cpu-720p", "amazon-attribution-720p", "amazon-game-performance-720p"):
            self.assertNotIn("native_x_renderer_resolution_scale", runner.profiles()[name]["cvars"])
        with tempfile.TemporaryDirectory() as temp, patch.object(runner.subprocess, "Popen") as popen:
            _, record = runner.start_metal_trace(4242, profile["metal_trace_seconds"], Path(temp), profile["metal_trace_instruments"])
            command = popen.call_args.args[0]
            self.assertEqual(command[command.index("--attach") + 1], "4242")
            self.assertEqual(command[command.index("--instrument") + 1], "Time Profiler")
            self.assertEqual(command[command.index("--time-limit") + 1], "15s")
            runner.start_metal_trace(4242, 8, Path(temp), template="Game Performance")
            command = popen.call_args.args[0]
            self.assertEqual(command[command.index("--template") + 1], "Game Performance")

    def test_level_memory_candidate_changes_only_reserve_and_confirms_runtime(self):
        with tempfile.TemporaryDirectory() as temp:
            a, ma = self.fixture(Path(temp), "A", 11, draws=350)
            b, mb = self.fixture(Path(temp), "B", 9.8, draws=350)
            ma["settings"] = runner.profiles()["level-1440p"]
            mb["settings"] = runner.profiles()["level-memory-1440p"]
            for path, manifest, reserve in [(a, ma, 256), (b, mb, 512)]:
                runner.write_json(path / "manifest.json", manifest)
                log = path / "logs/current.log"
                log.write_text(log.read_text().replace("acquire_wait_us=1000", "acquire_wait_us=0")
                               .replace("[NXR_ASYNC_SUBMISSION] enabled=false", "[NXR_ASYNC_SUBMISSION] enabled=true")
                               + f"[NXR_MEMORY_RESERVE] device_local_mb={reserve}\n")
            result = runner.compare(a, b)
            self.assertEqual(result["verdict"], "TIMING_THRESHOLD_MET", result["issues"])
            self.assertEqual(result["changed"], {"native_x_renderer_device_local_reserve_mb": [256, 512]})
            log = b / "logs/current.log"
            log.write_text(log.read_text().replace("device_local_mb=512", "device_local_mb=256"))
            self.assertEqual(runner.compare(a, b)["verdict"], "INVALID")

    def test_recorded_pin_rejects_wrong_loaded_driver(self):
        with tempfile.TemporaryDirectory() as temp:
            path, manifest = self.fixture(Path(temp), "A")
            manifest["driver_pin"] = {"sha256": "new-driver", "driver_info": "Pinned revision"}
            self.assertIn("pinned KosmicKrisp binary/revision not confirmed",
                          runner.inspect_capture(path, manifest)["issues"])

    def test_old_fence_pool_profile_cannot_run_on_metal4_pin(self):
        with self.assertRaisesRegex(ValueError, "incompatible with the Metal 4 pin"):
            runner.run_profile("fence-pool-720p", runner.profiles()["fence-pool-720p"], None)

    def test_interactive_unlimited_and_hidden_bounded(self):
        for profile in runner.profiles().values():
            if profile["visible"]:
                self.assertEqual(profile["timeout_seconds"], 0)
            else:
                self.assertGreater(profile["timeout_seconds"], 0)
                self.assertGreater(profile["frames"], 0)

    def test_cpu_sample_profile_is_diagnostic_and_bounded(self):
        profile = runner.profiles()["submit-sample-720p"]
        self.assertEqual(profile["kind"], "diagnostic")
        self.assertFalse(profile["visible"])
        self.assertEqual(profile["cpu_sample_seconds"], 5)
        self.assertGreaterEqual(profile["frames"], 1200)

    def test_cpu_sample_attaches_only_to_receipt_pid_and_writes_inside_run(self):
        with tempfile.TemporaryDirectory() as temp, patch.object(runner.subprocess, "Popen") as popen:
            directory = Path(temp)
            _, record = runner.start_cpu_sample(4242, 5, directory)
            self.assertEqual(popen.call_args.args[0], ["/usr/bin/sample", "4242", "5", "1", "-file", str(directory / "cpu-sample.txt")])
            self.assertEqual(record["command"][1], "4242")

    def test_named_profile_ignores_inherited_experiment_flags(self):
        inherited = {"EXTRA_ARGS": "--native_x_renderer_fill_ablation=true", "REFRESH": "60",
                     "VK_DRIVER_FILES": "/wrong/icd.json", "LAUNCH_MODE": "app"}
        with patch.dict(runner.os.environ, inherited), \
             patch.object(runner, "current_driver_pin", return_value={"artifact": "out/fake-pinned.dylib"}):
            env = runner.launch_environment(runner.profiles()["baseline-720p"], Path("/run"),
                                            Path("/run/input.trace"), Path("/game"), Path("/build"))
        self.assertNotIn("EXTRA_ARGS", env)
        self.assertNotIn("VK_DRIVER_FILES", env)
        self.assertEqual(env["REFRESH"], "120")
        self.assertEqual(env["LAUNCH_MODE"], "process")
        self.assertEqual(env["BASELINE_INTERVAL_LEAD"], "630")
        self.assertEqual(env["LAUNCH_MANAGED"], "1")
        self.assertEqual(env["KOSMICKRISP_LIB"], str(runner.ROOT / "out/fake-pinned.dylib"))

    def test_empty_cvar_value_is_one_argument(self):
        self.assertIn("--native_x_renderer_attribution_dir=",
                      runner.cvar_args(runner.profiles()["baseline-720p"]["cvars"]))

    def test_plan_never_launches_or_checks_power(self):
        with patch.object(sys, "argv", [str(TOOL), "plan", "play"]), \
             patch.object(runner, "run_profile") as launch, \
             patch.object(runner, "power_state") as power, contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(runner.main(), 0)
        launch.assert_not_called()
        power.assert_not_called()

    def fixture(self, root, name, mean=10, draws=800):
        path = root / name
        path.mkdir()
        (path / "logs").mkdir()
        (path / "logs/current.log").write_text("driverName: KosmicKrisp\nInput trace replay complete\n"
            "render scale: for a 2560x1378 output\nUsing VK_PRESENT_MODE_IMMEDIATE_KHR swap chain\n"
            "[Guest Swap Rate] 120.0 swaps/s\n"
            f"[NXR_PRESENT_CANDIDATE] acquire_wait_us={0 if name == 'A' else 1000} release_stale_interval=1 diagnostics=0\n"
            "[NXR_CANDIDATE] sparse_specialization_cache=false\n[NXR_CANDIDATE] compact_sampler_cache=false\n"
            "[NXR_ASYNC_SUBMISSION] enabled=false\n"
            "[NXR_AA_SCRATCH_POLICY] enabled=true\n"
            "[NXR_VERTEX_REQUEST_POLICY] batch=true\n"
            "[NXR_DESCRIPTOR_POLICY] enabled=false\n")
        with (path / "intervals.csv").open("w") as f:
            f.write("frame,swap_interval_ms,draws,drawn,failed,compiling\n")
            for i in range(600):
                f.write(f"{6000+i},{mean},{draws},{draws},0,0\n")
        settings = runner.profiles()["baseline-720p" if name == "A" else "acquire-720p"]
        manifest = {"id": name, "settings": settings, "status": "captured", "power_before": "AC Power",
                    "power_after": "AC Power", "binary_hashes": {"cosmicR": "same-build"},
                    "trace_sha256": "same-input", "game_sha256": "same-game", "config_sha256": "same-config",
                    "driver_sha256": "same-driver", "started_at": 100 if name == "A" else 200,
                    "ended_at": 170 if name == "A" else 270}
        runner.write_json(path / "manifest.json", manifest)
        return path, manifest

    def test_compare_reports_gain_without_claiming_visual_or_display_acceptance(self):
        with tempfile.TemporaryDirectory() as temp:
            a, _ = self.fixture(Path(temp), "A", 10)
            b, _ = self.fixture(Path(temp), "B", 8.8)
            result = runner.compare(a, b)
            self.assertEqual(result["verdict"], "TIMING_THRESHOLD_MET")
            self.assertFalse(result["B"]["display_refresh_verified"])
            self.assertEqual(result["B"]["visual_verdict"], "pending human review")

    def test_compare_rejects_wrong_build_and_diagnostic_run(self):
        with tempfile.TemporaryDirectory() as temp:
            a, _ = self.fixture(Path(temp), "A")
            b, mb = self.fixture(Path(temp), "B")
            mb["binary_hashes"] = {"cosmicR": "different-build"}
            mb["settings"]["kind"] = "diagnostic"
            runner.write_json(b / "manifest.json", mb)
            result = runner.compare(a, b)
            self.assertEqual(result["verdict"], "INVALID")
            self.assertIn("different binary_hashes", result["issues"])

    def test_compare_registered_clear_order_candidate_and_reversed_arms(self):
        with tempfile.TemporaryDirectory() as temp:
            a, ma = self.fixture(Path(temp), "A", 10)
            b, mb = self.fixture(Path(temp), "B", 11)
            mb["settings"] = runner.profiles()["commit-before-clear-720p"]
            log = b / "logs/current.log"
            log.write_text(log.read_text().replace("acquire_wait_us=1000", "acquire_wait_us=0"))
            runner.write_json(b / "manifest.json", mb)
            result = runner.compare(a, b)
            self.assertEqual(result["verdict"], "REJECT", result["issues"])
            self.assertEqual(result["gain_ms"], -1)
            ma["settings"]["cvars"]["native_x_renderer_commit_before_clear"] = True
            mb["settings"]["cvars"]["native_x_renderer_commit_before_clear"] = False
            runner.write_json(a / "manifest.json", ma)
            runner.write_json(b / "manifest.json", mb)
            self.assertIn("A must be the default control and B the registered candidate",
                          runner.compare(a, b)["issues"])

    def test_spin_pair_requires_runtime_confirmation_and_owns_captures(self):
        control = runner.profiles()["amazon-spin-control"]
        candidate = runner.profiles()["amazon-spin-hint"]
        self.assertTrue(control["capture_ppm"])
        self.assertEqual(runner.profile_arguments(control, Path("/run/A"))[-1],
                         "--native_x_renderer_capture_ppm=/run/A/frame.ppm")
        self.assertNotIn("native_x_renderer_capture_ppm", control["cvars"])
        with tempfile.TemporaryDirectory() as temp:
            a, ma = self.fixture(Path(temp), "A", 10)
            b, mb = self.fixture(Path(temp), "B", 8.8)
            for path, manifest, flag in ((a, ma, False), (b, mb, True)):
                manifest["settings"]["cvars"]["native_x_renderer_arm64_spin_hint"] = flag
                log = path / "logs/current.log"
                log.write_text(log.read_text().replace("acquire_wait_us=1000", "acquire_wait_us=0"))
                if flag:
                    manifest["settings"]["cvars"]["native_x_renderer_acquire_wait_us"] = 0
                runner.write_json(path / "manifest.json", manifest)
            self.assertIn("effective ARM64 queue-wait policy not confirmed", runner.compare(a, b)["B"]["issues"])
            for path, flag in ((a, "false"), (b, "true")):
                log = path / "logs/current.log"
                log.write_text(log.read_text() + f"[NXR_QUEUE_WAIT_POLICY] arm64_spin_hint={flag} threaded=true\n")
            result = runner.compare(a, b)
            self.assertEqual(result["verdict"], "TIMING_THRESHOLD_MET", result["issues"])
            self.assertEqual(result["changed"], {"native_x_renderer_arm64_spin_hint": [False, True]})
        self.assertEqual({k: v for k, v in control.items() if k not in ("cvars", "description")},
                         {k: v for k, v in candidate.items() if k not in ("cvars", "description")})

    def test_register_debug_candidate_requires_runtime_confirmation(self):
        with tempfile.TemporaryDirectory() as temp:
            path, manifest = self.fixture(Path(temp), "A")
            manifest["settings"]["cvars"]["gpu_lazy_register_debug"] = True
            self.assertIn("effective register-debug policy not confirmed", runner.inspect_capture(path, manifest)["issues"])
            log = path / "logs/current.log"
            log.write_text(log.read_text() + "[GPU_REGISTER_DEBUG] lazy_metadata=true\n")
            self.assertTrue(runner.inspect_capture(path, manifest)["valid_capture"])

    def test_async_candidate_requires_effective_runtime_flag(self):
        with tempfile.TemporaryDirectory() as temp:
            a, _ = self.fixture(Path(temp), "A", 10)
            b, mb = self.fixture(Path(temp), "B", 8.8)
            mb["settings"] = runner.profiles()["async-submit-720p"]
            runner.write_json(b / "manifest.json", mb)
            log = b / "logs/current.log"
            log.write_text(log.read_text().replace("acquire_wait_us=1000", "acquire_wait_us=0"))
            self.assertIn("effective async submission setting not confirmed", runner.compare(a, b)["B"]["issues"])
            log.write_text(log.read_text().replace("[NXR_ASYNC_SUBMISSION] enabled=false", "[NXR_ASYNC_SUBMISSION] enabled=true"))
            result = runner.compare(a, b)
            self.assertEqual(result["verdict"], "TIMING_THRESHOLD_MET", result["issues"])

    def test_fence_pool_candidate_requires_effective_runtime_flag(self):
        with tempfile.TemporaryDirectory() as temp:
            a, _ = self.fixture(Path(temp), "A", 10)
            b, mb = self.fixture(Path(temp), "B", 8.8)
            mb["settings"] = runner.profiles()["fence-pool-720p"]
            runner.write_json(b / "manifest.json", mb)
            log = b / "logs/current.log"
            log.write_text(log.read_text().replace("acquire_wait_us=1000", "acquire_wait_us=0"))
            self.assertIn("effective KosmicKrisp fence pool setting not confirmed", runner.compare(a, b)["B"]["issues"])
            log.write_text(log.read_text() + "[KK_FENCE_POOL] enabled=true\n")
            result = runner.compare(a, b)
            self.assertEqual(result["verdict"], "TIMING_THRESHOLD_MET", result["issues"])

    def test_resigning_same_verified_build_does_not_invalidate_comparison(self):
        with tempfile.TemporaryDirectory() as temp:
            a, ma = self.fixture(Path(temp), "A")
            b, mb = self.fixture(Path(temp), "B")
            identity = {"schema": 1, "binary_inputs": {"cosmicR": "same-source"},
                        "packaging_inputs": {"entitlements": "same-entitlements"}}
            ma["build_identity"] = mb["build_identity"] = identity
            mb["binary_hashes"]["cosmicR"] = "different-signature-envelope"
            runner.write_json(a / "manifest.json", ma)
            runner.write_json(b / "manifest.json", mb)
            self.assertEqual(runner.compare(a, b)["verdict"], "REJECT")
            mb["build_identity"] = identity | {"binary_inputs": {"cosmicR": "different-source"}}
            runner.write_json(b / "manifest.json", mb)
            self.assertIn("different build_identity", runner.compare(a, b)["issues"])

    def test_capture_rejects_idle_scene_partial_data_and_60_hz_cap(self):
        with tempfile.TemporaryDirectory() as temp:
            path, manifest = self.fixture(Path(temp), "A", draws=20)
            (path / "logs/current.log").write_text((path / "logs/current.log").read_text().replace("120.0", "60.0"))
            lines = (path / "intervals.csv").read_text().splitlines()
            (path / "intervals.csv").write_text("\n".join(lines[:100]) + "\n")
            result = runner.inspect_capture(path, manifest)
            self.assertFalse(result["valid_capture"])
            self.assertEqual(len(result["issues"]), 3)

    def test_capture_rejects_runtime_cli_parse_failure_even_with_good_frames(self):
        with tempfile.TemporaryDirectory() as temp:
            path, manifest = self.fixture(Path(temp), "A")
            (path / "process.log").write_text("cvar: CLI11  parse error: --native_x_renderer_resolution_scale: At most 1 required but received 2\n")
            result = runner.inspect_capture(path, manifest)
            self.assertFalse(result["valid_capture"])
            self.assertIn("runtime rejected command-line settings; inspect process.log", result["issues"])

    def test_stale_log_cannot_arm_new_replay_and_rotation_keeps_identity(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp)
            old = path / "cosmic_destruct_001.log"
            old.write_text("Input trace: mode=replay path='/old/input.trace'\nInput trace replay complete\n")
            observer = runner.ReplayObserver(path, Path("/new/input.trace"))
            self.assertEqual(observer.poll(), "")
            current = path / "cosmic_destruct_002.log"
            current.write_text("Input trace: mode=replay path='/new/input.trace'\n")
            self.assertIn("/new/input.trace", observer.poll())
            current.rename(path / "cosmic_destruct_002.1.log")
            current.write_text("Input trace replay complete\n")
            self.assertEqual(observer.poll().strip(), "Input trace replay complete")
            self.assertEqual(len(observer.paths()), 2)

    def test_replay_completion_split_between_polls_is_not_lost(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp)
            log = path / "cosmic_destruct_002.log"
            log.write_text("Input trace: mode=replay path='/new/input.trace'\nInput trace replay compl")
            observer = runner.ReplayObserver(path, Path("/new/input.trace"))
            self.assertNotIn("Input trace replay complete", observer.poll())
            with log.open("a") as stream:
                stream.write("ete\n")
            self.assertIn("Input trace replay complete", observer.poll())

    def test_normal_texture_invalidation_is_not_an_input_failure(self):
        text = "[info] Input trace: mode=replay path='/new/input.trace'\n"
        text += "[info] 8 resolve targets (0 invalidated by guest memory changes)\n"
        self.assertIsNone(runner.input_trace_error(text))
        text += "[error] Input trace: invalid or out-of-order input trace row\n"
        self.assertIn("invalid or out-of-order", runner.input_trace_error(text))
        self.assertIn("recording failed", runner.input_trace_error("[error] Input trace recording failed: disk full\n"))

    def test_presentation_report_excludes_startup_and_labels_partial_windows(self):
        text = ("[NXR_PRESENT_PHASE] phase=flush presents=600 calls=600 ms_per_present=0.5 max_call_ms=95\n"
                "renderer: frame 600: 6 draw calls\n"
                "[NXR_PRESENT_PHASE] phase=flush presents=600 calls=600 ms_per_present=1.6 max_call_ms=2.5\n"
                "renderer: frame 6600: 801 draw calls\n"
                "[NXR_PRESENT_PHASE] phase=flush presents=600 calls=600 ms_per_present=1.57 max_call_ms=2.6\n"
                "renderer: frame 7200: 795 draw calls\n")
        windows = runner.presentation_windows(text, 6232, 7431)
        self.assertEqual(len(windows), 2)
        self.assertEqual(windows[0]["first_frame"], 6001)
        self.assertEqual(windows[0]["overlap_frames"], 369)
        self.assertFalse(windows[0]["fully_within_capture"])
        self.assertTrue(windows[1]["fully_within_capture"])
        self.assertEqual(windows[1]["phases"]["flush"]["ms_per_present"], 1.57)

    def test_cleanup_never_signals_unrelated_pid(self):
        with patch.object(runner, "game_processes", return_value={42: "/other/cosmicR.app/Contents/MacOS/cosmicR"}), \
             patch.object(runner.os, "kill") as kill:
            runner.stop_owned_process(42, "/our/cosmicR.app/Contents/MacOS/cosmicR")
        kill.assert_not_called()

    def test_partial_row_is_not_counted_as_complete(self):
        with tempfile.TemporaryDirectory() as temp:
            path, _ = self.fixture(Path(temp), "A")
            with (path / "intervals.csv").open("a") as stream:
                stream.write("6600,9.1,800")
            with self.assertRaisesRegex(ValueError, "partial interval row"):
                runner.interval_summary(path / "intervals.csv")

    def test_managed_lifecycle_archives_and_stops_only_receipt_pid(self):
        # Both successful capture and early guest exit use a stub launcher, never a real app.
        for completes, tracing, trace_success in ((True, False, True), (False, False, True), (True, True, True), (True, True, False)):
            with self.subTest(completes=completes, tracing=tracing, trace_success=trace_success), tempfile.TemporaryDirectory() as temp:
                root = Path(temp)
                runs, build, game = root / "runs", root / "build", root / "game"
                macos = build / "cosmicR.app/Contents/MacOS"
                (macos / "logs").mkdir(parents=True)
                game.mkdir()
                (game / "default.xex").write_text("synthetic test fixture, not game data")
                (build / "cosmic_destruct").write_text("fixture")
                for file in ("cosmicR", "librexruntime.dylib", "librexgpu-xenos.dylib", "libvulkan.1.dylib", "cosmic_destruct.toml", "driver"):
                    (macos / file).write_text("fixture")
                (macos / "kosmickrisp_icd.json").write_text(json.dumps({"ICD": {"library_path": str(macos / "driver")}}))
                trace = root / "source.trace"
                trace.write_text("fixture input")
                args = types.SimpleNamespace(build_dir=build, game_data=game, trace=trace)

                def launch(command, **kwargs):
                    if command[0].endswith("launch-app"):
                        env = kwargs["env"]
                        directory = Path(env["BASELINE_DIR"])
                        Path(env["DIAG_DIR"]).mkdir()
                        (macos / "logs/cosmic_destruct_001.log").write_text(
                            f"Input trace: mode=replay path='{env['INPUT_TRACE']}'\nInput trace replay complete\n"
                            "[info] 8 resolve targets (0 invalidated by guest memory changes)\n"
                            "driverName: KosmicKrisp\nfor a 2560x1378 output\n"
                            "driverInfo: Fixture driver\n"
                            "Using VK_PRESENT_MODE_IMMEDIATE_KHR swap chain\n[Guest Swap Rate] 120.0 swaps/s\n"
                            "[NXR_PRESENT_CANDIDATE] acquire_wait_us=0 release_stale_interval=1 diagnostics=0\n"
                            "[NXR_CANDIDATE] sparse_specialization_cache=false\n[NXR_CANDIDATE] compact_sampler_cache=false\n"
                            "[NXR_ASYNC_SUBMISSION] enabled=false\n"
                            "[NXR_AA_SCRATCH_POLICY] enabled=true\n"
                            "[NXR_VERTEX_REQUEST_POLICY] batch=true\n"
                            "[NXR_DESCRIPTOR_POLICY] enabled=false\n")
                        runner.write_json(Path(env["LAUNCH_RECEIPT"]),
                                          {"pid": 42, "executable": str(macos / "cosmicR"), "argv": []})
                        runner.write_json(Path(env["PACKAGE_IDENTITY_PATH"]),
                                          {"schema": 1, "binary_inputs": {"cosmicR": "fixture"}})
                        if completes:
                            (directory / "intervals.csv").write_text(
                                "frame,swap_interval_ms,draws,drawn,failed,compiling\n" +
                                "".join(f"{i},9.1,800,800,0,0\n" for i in range(6000, 6600)))
                    return subprocess.CompletedProcess(command, 0, stdout="fixture", stderr="")

                class Trace:
                    returncode = None
                    def poll(self): return self.returncode
                    def wait(trace_self, timeout):
                        # Saving a trace must never extend the owned game's lifetime.
                        self.assertTrue(stop.called)
                        trace_self.returncode = 0 if trace_success else -9
                        return trace_self.returncode
                def start_trace(pid, seconds, directory):
                    (directory / "metal.trace").mkdir()
                    return Trace(), {"started_at": runner.time.time() - 100, "diagnostic_only": True}

                with patch.object(runner, "RUNS", runs), patch.object(runner, "power_state", return_value="AC Power"), \
                     patch.object(runner, "current_driver_pin", return_value={"artifact": str(macos / "driver"), "sha256": runner.digest(macos / "driver"), "driver_info": "Fixture driver"}), \
                     patch.object(runner, "game_processes", return_value={}), patch.object(runner.subprocess, "run", side_effect=launch), \
                     patch.object(runner, "start_metal_trace", side_effect=start_trace),                      patch.object(runner, "stop_owned_process") as stop, contextlib.redirect_stdout(io.StringIO()), \
                     contextlib.redirect_stderr(io.StringIO()):
                    profile = runner.profiles()["baseline-720p"]
                    if tracing: profile["metal_trace_seconds"] = 8
                    code = runner.run_profile("baseline-720p", profile, args)
                    self.assertEqual(code, 0 if completes and trace_success else 1)
                    stop.assert_called_once_with(42, str(macos / "cosmicR"))
                directory = Path(runner.read_json(runs / "latest.json")["directory"])
                self.assertTrue((directory / "logs/cosmic_destruct_001.log").exists())
                self.assertTrue((directory / "summary.json").exists())
                self.assertEqual(runner.read_json(directory / "manifest.json")["status"], "captured" if completes and trace_success else "failed")
                if not trace_success:
                    self.assertIn("Instruments trace missing or failed; inspect metal-trace-command.log", runner.read_json(directory / "summary.json")["issues"])


if __name__ == "__main__":
    unittest.main()
