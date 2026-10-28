# Input-route recording for Ben diagnostics

Implementation and commands are in
[the runner's INPUT_RECORDING.md](../../cosmicR-gpu-runner/INPUT_RECORDING.md).

The SDK now supports opt-in `input_record_path`, `input_replay_path` and
`input_replay_clock` flags. It records post-merge user-0 controller state
transitions at `InputSystem::GetState`, with both elapsed time and poll count.
Replay owns that same user-0 boundary. Physical guest logic is unchanged;
there are no global keyboard hooks, skipped scenes or game save-state claims.

The bridge creates a private per-job `input.trace`, accepts a completed source
recording by job ID, validates/copies it for replay and retains its SHA-256.
`finish-recording JOB_ID` requests completion once controls are released. The
runner stops after the persisted end marker. A partial route cannot replay.
The 900-second recording bound remains in force; a successful route still
needs a human framing check and actual Ben draw evidence on replay.

The user restarted the Aqua bridge from Terminal. The new runtime passed a
real hidden frame-120 GPU readback and neutral-replay smoke, and is installed.
The previous runtime is retained under ignored
`out/input-recording-20261024T171746Z/` along with configuration backups.

The user then navigated to Ben and confirmed full-body framing. Original
recording job `c564718ec3e149bab563184d2ba39d8d` contains 342 transitions,
144.978895 seconds and 6,892 polls, SHA-256
`199abd84346dfddc07337bb3f4dac0debcd67f6be68abd395e9f8e8b65841ea5`.
Both the job artifact and an exact backup (`human-route-original.trace`) are
retained. Controller drift delayed the original finish; the recorder now
accepts resting stick positions only when finish is explicitly requested,
preserves the raw route and appends a terminal neutral release if needed.
The real drift pattern failed a regression before the fix and now passes.

Validation: 49 runner Python fixtures passed before the drift follow-up; the
updated focused CMake suite passes 6/6 and trace-validator tests pass 4/4.
The recording ended normally (`recording_complete`, child 0), the bridge
certified cleanup, and the prior launch config/diagnostic gate were restored.
The initial time-timed replay (`d47847e1df0043d995708d8456a2c256`) delivered
the stream but timed out before frame 6000. A short poll-timed trial also
timed out. The clean poll-timed replay
`209cbe6d0b224f5b8273fc322e848d0f` then captured frame 6000 at 1×, in 184.88
seconds, with Ben's full body visible. It exited normally and restored the
prior config/diagnostic gate. The bridge certified cleanup; the nested runner
could not certify its own process-group probe due to EPERM.

The original input hash is unchanged. Capture stopped before the trace's idle
end marker, so `input_replay_complete=false` is expected and must not be
represented as complete input delivery. The user has not yet confirmed exact
replay framing, and no rendering correctness judgment was made. Screenshot:
`out/input-recording-20261024T171746Z/replay-frame6000.png`.

The reusable `cosmicR-gpu-runner/tools/replay-ben` helper encodes this setup,
checks the saved route hash, and restores launch configuration after the
bounded job ends. Its dry run passes; no additional live repeat has been run
merely to validate the helper wrapper.
